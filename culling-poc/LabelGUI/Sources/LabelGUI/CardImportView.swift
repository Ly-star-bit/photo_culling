import SwiftUI
import AppKit
import Combine

// MARK: - 插卡检测 + 确认框（导入本身在 CardImport.swift）

extension Notification.Name {
    /// 文件夹菜单「从存储卡导入…」：看看现在插着哪些卡。
    static let cardImportRequested = Notification.Name("cardImportRequested")
}

/// 跟着 app 活的：听挂载 / 卸载通知，有相机存储卡就排队弹确认框；点了「导入」的卡也在这里排队，
/// 一张导完接下一张。只在真开界面时 `start()`（无头模式根本走不到 LabelGUIApp）。
@MainActor
final class CardImportCenter: ObservableObject {
    struct Offer: Identifiable {
        let volume: CardImporter.Volume
        var plan: CardImporter.Plan?
        var error: String?
        var includeImported = false
        /// 读卡时的进度话（要逐字节核对目标里已有的同名文件时可能读很久）。
        var planningNote: String?
        /// 这次导到哪：默认按记住的导入位置；「这次导进已有的文件夹」「这次导到「图片」」只管这一张卡。
        var choice: CardImporter.DestinationChoice = .saved
        /// 导入位置说不通（外接盘没插上、文件夹没了、写不进去）：不出计划、不导，框里说清楚 ——
        /// 绝不悄悄换回系统盘。
        var targetIssue: String?
        /// 这张卡「这次不备份」（备份盘没带、不想等）。
        var skipBackup = false
        /// 开着备份、备份位置说不通（备份盘没插上……）：同样不导，让用户插上、换位置或者「这次不备份」——
        /// 开着备份的人以为会有两份，不能悄悄只导一份。
        var backupIssue: String?
        var id: String { volume.id }
        var planning: Bool { plan == nil && error == nil && targetIssue == nil && backupIssue == nil }
    }

    /// 点了「导入」、还没开始的（前面有导入或分析在跑）。
    struct Pending {
        let plan: CardImporter.Plan
        let analyzeAfter: Bool
        var ejectAfter = false
    }

    @Published var offer: Offer?
    /// 排队等着导的卡。有排队的，前一张导完先不分析（BatchStore.queuedCardImports），最后一张导完再分析。
    @Published private(set) var pending: [Pending] = [] {
        didSet { store?.queuedCardImports = pending.count }
    }
    private var queue: [CardImporter.Volume] = []
    private var observers: [NSObjectProtocol] = []
    /// 每次重新读卡加一：「以前导入过的也再导一遍」来回点时，晚到的旧结果不算。
    private var planToken = 0
    /// 正在读卡出计划的取消旗：关掉确认框、卡拔了、重读时举旗 —— 别让后台还在把整张卡读一遍。
    private var planCancel: AnalysisEngine.CancelFlag?
    /// 启动时悄悄读的卡（有新照片才弹），卡拔了就停。
    private var launchScans: [String: AnalysisEngine.CancelFlag] = [:]
    /// 排队的卡等前面的导入 / 分析停下来。
    private var idleWatch: AnyCancellable?
    private weak var store: BatchStore?

    /// 启动时插着的卡点过「不导入」就记一笔（卡 + 这批新照片），下次启动别再问；重新插卡照样问。
    private static let dismissedKey = "cardImport.dismissed"

    /// 导到哪（导入根目录）：appDataDir/card_import_settings.json，确认框里「更改」改它。
    @Published var settings: CardImporter.DestinationSettings
    /// 确认框里正开着选文件夹的面板：BatchStore.openFinishedImportIfReady 这时先不切场次（同 BatchView 的
    /// modalPanelOpen，那个是 BatchView 自己的状态，管不到这里的面板）。
    static var pickingFolder = false

    init(store: BatchStore) {
        self.store = store
        self.settings = CardImporter.DestinationSettings.load(from: appDataDir)
    }

    func start() {
        guard observers.isEmpty, !AppRuntime.headless else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.didMountNotification, object: nil,
                                               queue: .main) { [weak self] note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            MainActor.assumeIsolated { self?.probe(url) }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil,
                                               queue: .main) { [weak self] note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            MainActor.assumeIsolated { self?.unmounted(url) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .cardImportRequested, object: nil,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scanMounted(manual: true) }
        })
        // 开 app 之前就插着的卡：有新照片才问（导过的卡一直插着，别每次启动都弹）。
        scanMounted(manual: false)
    }

    /// 插上一个盘：是相机存储卡就问（读卡在后台 —— 第一次访问可移除宗卷会等系统授权框）。
    private func probe(_ root: URL) {
        Task.detached(priority: .userInitiated) {
            guard let volume = CardImporter.cardVolume(at: root) else { return }
            await MainActor.run { [weak self] in self?.enqueue(volume) }
        }
    }

    private func scanMounted(manual: Bool) {
        Task.detached(priority: .userInitiated) {
            let cards = CardImporter.mountedCards()
            let denied = manual && cards.isEmpty && CardImporter.removableAccessDenied()
            await MainActor.run { [weak self] in
                guard let self else { return }
                if cards.isEmpty {
                    if denied {
                        self.store?.lastError = "插着的卡读不了：系统设置 › 隐私与安全性 › 文件与文件夹 › 选片工具 › 打开「可移除的宗卷」"
                    } else if manual {
                        self.store?.lastError = "没找到相机存储卡（插上之后根目录要有 DCIM，或者相机录视频建的文件夹，如 PRIVATE、XFVC）"
                    }
                    return
                }
                for card in cards {
                    if manual { self.enqueue(card) } else { self.offerIfNew(card) }
                }
            }
        }
    }

    /// 启动时用：先在后台读完卡，有新照片、而且这批没被「不导入」过才弹。
    private func offerIfNew(_ volume: CardImporter.Volume) {
        let ledgerURL = appDataDir.appendingPathComponent(CardImporter.ledgerFileName)
        let settings = self.settings
        let flag = AnalysisEngine.CancelFlag()
        launchScans[volume.root.path] = flag
        Task.detached(priority: .utility) {
            // 和确认框同一个目标（记住的导入位置、备份位置）。在后台找：网络盘卡住时别卡界面。
            let target = CardImporter.target(settings: settings, choice: .saved)
            let backup = CardImporter.backupTarget(settings: settings, primary: target)
            let plan = try? CardImporter.plan(source: volume.root, destination: target.destination,
                                              mustExist: target.mustExist, backup: backup?.issue == nil ? backup : nil,
                                              ledger: CardImporter.Ledger.load(from: ledgerURL),
                                              includeImported: false, includeVideos: settings.videosOn,
                                              cancel: flag)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.launchScans[volume.root.path] = nil
                guard let plan, !flag.isSet, plan.hasNew, !Self.wasDismissed(volume, plan) else { return }
                // 导入位置 / 备份位置说不通（外接盘没插上）：照样问，框里重读一遍、把原因说清楚。
                let clear = target.issue == nil && backup?.issue == nil
                self.enqueue(volume, plan: clear ? plan : nil)
            }
        }
    }

    private func enqueue(_ volume: CardImporter.Volume, plan: CardImporter.Plan? = nil) {
        if offer?.volume == volume || queue.contains(volume) { return }
        // 已经点了导入（排着队 / 正在导）的卡：启动时那次慢慢读卡的结果晚到了，别再问一遍（审查发现）。
        if pending.contains(where: { $0.plan.source.path == volume.root.path })
            || store?.importingSource?.path == volume.root.path || store?.videoLane.holds(volume.root) == true { return }
        if offer == nil {
            present(volume, plan: plan)
        } else {
            queue.append(volume)
        }
    }

    private func present(_ volume: CardImporter.Volume, plan: CardImporter.Plan? = nil) {
        // 这张卡启动时那次后台读卡不用再等了（框已经弹出来，会自己重读）。
        launchScans[volume.root.path]?.set()
        offer = Offer(volume: volume, plan: plan)
        if plan == nil { replan(includeImported: false) }
        // 在别的 app 里插的卡：Dock 图标跳一下。
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
    }

    /// 读卡出计划（「以前导入过的也再导一遍」切换时重读）。
    func replan(includeImported: Bool) {
        guard var current = offer else { return }
        planCancel?.set()
        let flag = AnalysisEngine.CancelFlag()
        planCancel = flag
        planToken += 1
        let token = planToken
        let volume = current.volume
        current.plan = nil
        current.error = nil
        current.planningNote = nil
        current.includeImported = includeImported
        current.targetIssue = nil
        current.backupIssue = nil
        offer = current
        let settings = self.settings
        let choice = current.choice
        let skipBackup = current.skipBackup
        let ledgerURL = appDataDir.appendingPathComponent(CardImporter.ledgerFileName)
        Task.detached(priority: .userInitiated) {
            // 导到哪、备份到哪：在后台找（书签、卷、写权限 —— 网络盘卡住时别卡界面）。说不通就不出计划。
            let target = CardImporter.target(settings: settings, choice: choice)
            let backup = CardImporter.backupTarget(settings: settings, primary: target, skip: skipBackup)
            if target.issue != nil || backup?.issue != nil {
                await MainActor.run { [weak self] in
                    guard let self, token == self.planToken, self.offer?.volume == volume, !flag.isSet else { return }
                    self.offer?.targetIssue = target.issue
                    self.offer?.backupIssue = target.issue == nil ? backup?.issue : nil
                }
                return
            }
            let result: Result<CardImporter.Plan, Error> = Result {
                try CardImporter.plan(source: volume.root, destination: target.destination, mustExist: target.mustExist,
                                      backup: backup,
                                      ledger: CardImporter.Ledger.load(from: ledgerURL),
                                      includeImported: includeImported, includeVideos: settings.videosOn,
                                      cancel: flag) { note in
                    Task { @MainActor [weak self] in
                        guard let self, token == self.planToken, self.offer?.volume == volume else { return }
                        self.offer?.planningNote = note
                    }
                }
            }
            await MainActor.run { [weak self] in
                guard let self, token == self.planToken, self.offer?.volume == volume, !flag.isSet else { return }
                switch result {
                case .success(let plan): self.offer?.plan = plan
                case .failure(let error): self.offer?.error = Self.explain(error)
                }
            }
        }
    }

    // MARK: 导到哪

    /// 「换个导入位置…」：选一个文件夹当导入根目录（记住，以后插卡都导到它里面按日期建的子文件夹）。
    func chooseRoot() {
        let start = settings.root.map { URL(fileURLWithPath: $0.path) }
            ?? CardImporter.defaultDestination().deletingLastPathComponent()
        guard let url = Self.pickFolder(prompt: "导入到这里",
                                        message: "以后插卡都导到这个文件夹里，按导入那天建子文件夹（如 20261104）。可以选外接盘",
                                        start: start) else { return }
        settings.root = CardImporter.savedFolder(for: url)
        settings.save(to: appDataDir)
        replan(choice: .saved)
    }

    /// 「这次导进一个已有的文件夹…」：追加到已有场次（不建日期子文件夹、不记住）。
    func chooseExistingFolder() {
        let start = offer?.plan?.destination.deletingLastPathComponent()
        guard let url = Self.pickFolder(prompt: "导进这个文件夹",
                                        message: "这张卡的照片直接放进这个文件夹（比如追加到已有的场次），同名的不覆盖",
                                        start: start) else { return }
        replan(choice: .existing(url))
    }

    /// 「改成导进那个文件夹」：勾了重导、以前导到的文件夹还在却不是这次的目标时（多半是来补备份的），这张卡改成导进
    /// 那个文件夹 —— 已经在那里的不会重复复制，只补备份。
    func useExistingFolder(_ folder: URL) { replan(choice: .existing(folder)) }

    /// 记住的导入位置不在时：「这次导到「图片」」（用户自己点的，不是悄悄换的）。
    func usePicturesOnce() { replan(choice: .pictures) }

    /// 这张卡改回按记住的导入位置。
    func useSaved() { replan(choice: .saved) }

    /// 「以后导到「图片」」：不记导入根目录了。
    func resetRoot() {
        settings.root = nil
        settings.save(to: appDataDir)
        replan(choice: .saved)
    }

    /// 「同时备份一份到另一块盘」开关。打开时还没选过备份位置就先选（不选就还是关着）。
    func setBackupEnabled(_ on: Bool) {
        if on && settings.backup == nil {
            // 开关的回调里别直接跑模态面板：下一拍再开。
            DispatchQueue.main.async { [weak self] in self?.chooseBackupRoot() }
            return
        }
        settings.backupEnabled = on
        settings.save(to: appDataDir)
        offer?.skipBackup = false
        replan(includeImported: offer?.includeImported ?? false)
    }

    /// 「导完推出存储卡」：记住。不影响计划，不用重读。
    func setEjectAfter(_ on: Bool) {
        settings.ejectAfter = on
        settings.save(to: appDataDir)
    }

    /// 「视频也导入」开关：记住，重新出计划（空间、个数都跟着变）。
    func setImportVideos(_ on: Bool) {
        settings.importVideos = on
        settings.save(to: appDataDir)
        replan(includeImported: offer?.includeImported ?? false)
    }

    /// 「换个备份位置…」：选第二块盘上的文件夹（记住；在它里面建和导入位置同名的文件夹）。
    func chooseBackupRoot() {
        let start = settings.backup.map { URL(fileURLWithPath: $0.path) } ?? URL(fileURLWithPath: "/Volumes")
        guard let url = Self.pickFolder(prompt: "备份到这里",
                                        message: "每次导卡同时往这里写第二份（选另一块盘：一块坏了还有一份）。同样校验、绝不覆盖",
                                        start: start) else { return }
        settings.backup = CardImporter.savedFolder(for: url)
        settings.backupEnabled = true
        settings.save(to: appDataDir)
        offer?.skipBackup = false
        replan(includeImported: offer?.includeImported ?? false)
    }

    /// 「这次不备份」：只管这张卡（用户自己点的）。
    func skipBackupOnce() {
        guard offer != nil else { return }
        offer?.skipBackup = true
        replan(includeImported: offer?.includeImported ?? false)
    }

    private func replan(choice: CardImporter.DestinationChoice) {
        guard offer != nil else { return }
        offer?.choice = choice
        replan(includeImported: offer?.includeImported ?? false)
    }

    /// 选文件夹的面板（只在界面里点「更改」时开；无头模式不开）。
    private static func pickFolder(prompt: String, message: String, start: URL?) -> URL? {
        guard !AppRuntime.headless else { return nil }
        pickingFolder = true
        defer { pickingFolder = false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        panel.message = message
        panel.directoryURL = start
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// 「不导入」/「好」。卡上有读不出来的地方就不记「不导入」：那次看到的不全，下次启动还要问。
    func dismiss() {
        planCancel?.set()
        if let offer, let plan = offer.plan, plan.hasNew, plan.scanProblems.isEmpty {
            Self.rememberDismissed(offer.volume, plan)
        }
        offer = nil
        showNext()
    }

    /// 「导入」：关掉框、排进队（进度条、取消都在批量页顶栏）。
    func confirm(analyzeAfter: Bool) {
        guard let plan = offer?.plan, store != nil else { return }
        offer = nil
        pending.append(Pending(plan: plan, analyzeAfter: analyzeAfter, ejectAfter: settings.ejectOn))
        pump()
        showNext()
    }

    /// 排在最前面的那张能开始就开始：闲着 → 导；在分析 → 停下分析再导（已分析的下次直接复用，导完会
    /// 再分析 —— 确认框上写的是「停下分析并导入」）；在导别的卡、或者做别的事（导出、VLM）→ 等它做完。
    /// 以前只有一个等待位：分析停下来的那一会儿又确认了一张卡，前一张就悄悄没了（审查发现）。
    private func pump() {
        // 只有视频要导的：直接交给后台那条线，不等、也不停下正在跑的分析。
        while let store, let next = pending.first, !next.plan.hasPhotoWork, next.plan.hasVideoWork {
            pending.removeFirst()
            store.importFromCard(next.plan, analyzeAfter: next.analyzeAfter, ejectAfter: next.ejectAfter)
        }
        guard let store, let next = pending.first else {
            idleWatch = nil
            return
        }
        if store.isRunning {
            if store.analyzing { store.cancel() }
            guard idleWatch == nil else { return }
            // $isRunning 在赋值之前发值：等它真落成 false 的下一拍再看。
            idleWatch = store.$isRunning.filter { !$0 }.first().sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.idleWatch = nil
                    self?.pump()
                }
            }
            return
        }
        pending.removeFirst()
        store.importFromCard(next.plan, analyzeAfter: next.analyzeAfter, ejectAfter: next.ejectAfter)
        // 后面还有排队的：这张导完 isRunning 落回 false 时接着来。
        if !pending.isEmpty { pump() }
    }

    private func showNext() {
        guard offer == nil, !queue.isEmpty else { return }
        present(queue.removeFirst())
    }

    private func unmounted(_ url: URL) {
        queue.removeAll { $0.root.path == url.path }
        store?.cardUnmounted(url)
        launchScans[url.path]?.set()
        // 排着队还没开始导的卡被拔了：不导了，说一声（不然轮到它时报「卡不见了」，用户不知道是哪张）。
        let dropped = pending.filter { $0.plan.source.path == url.path }
        if !dropped.isEmpty {
            pending.removeAll { $0.plan.source.path == url.path }
            for d in dropped {
                store?.addImportNotice("存储卡「\(d.plan.sourceName)」排着队等导入的时候被拔掉了，没导")
            }
        }
        if offer?.volume.root.path == url.path {
            planCancel?.set()
            offer = nil
            showNext()
        }
    }

    private static func explain(_ error: Error) -> String {
        if let code = CardImporter.posixCode(error), code == EPERM || code == EACCES {
            return "没有读存储卡的权限：系统设置 › 隐私与安全性 › 文件与文件夹 › 选片工具 › 打开「可移除的宗卷」"
        }
        return "读不了这张卡：\(CardImporter.describe(error))"
    }

    // 「不导入」的记忆：卡的 UUID（没有就用卷名）+ 这批新照片、新视频的个数和大小。

    private static func dismissSignature(_ volume: CardImporter.Volume, _ plan: CardImporter.Plan) -> String {
        "\(volume.uuid ?? volume.name)|\(plan.fileCount)|\(plan.totalBytes)"
    }

    // 记在视图设置里（AppRuntime.viewDefaults）：界面就是 UserDefaults.standard；无头（--card-ui --events 点「不导入」）只落临时的那份。
    private static func wasDismissed(_ volume: CardImporter.Volume, _ plan: CardImporter.Plan) -> Bool {
        (AppRuntime.viewDefaults.stringArray(forKey: dismissedKey) ?? []).contains(dismissSignature(volume, plan))
    }

    private static func rememberDismissed(_ volume: CardImporter.Volume, _ plan: CardImporter.Plan) {
        var list = AppRuntime.viewDefaults.stringArray(forKey: dismissedKey) ?? []
        list.removeAll { $0.hasPrefix((volume.uuid ?? volume.name) + "|") }
        list.append(dismissSignature(volume, plan))
        AppRuntime.viewDefaults.set(Array(list.suffix(30)), forKey: dismissedKey)
    }
}

// MARK: - 确认框

struct CardImportSheet: View {
    @ObservedObject var center: CardImportCenter
    @ObservedObject var store: BatchStore
    /// 点了「导入」（ContentView 切到批量页看进度）。
    var onImport: () -> Void = {}
    @AppStorage("cardImport.analyzeAfter", store: AppRuntime.viewDefaults) private var analyzeAfter = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let offer = center.offer {
                header(offer)
                details(offer)
                ThemedDivider()
                footer(offer)
            }
        }
        .padding(22)
        .frame(width: 480)
    }

    private func header(_ offer: CardImportCenter.Offer) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "sdcard.fill")
                .font(.system(size: 30))
                .foregroundStyle(AppPalette.warning)
                .frame(width: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text("发现存储卡「\(offer.volume.name)」").font(.title3.bold())
                Text(headline(offer)).font(.callout).foregroundStyle(AppPalette.secondary)
            }
        }
    }

    private func headline(_ offer: CardImportCenter.Offer) -> String {
        if offer.error != nil { return "读卡出了问题" }
        if offer.targetIssue != nil { return "导入位置找不到" }
        if offer.backupIssue != nil { return "备份位置找不到" }
        guard let plan = offer.plan else { return "正在读取存储卡…" }
        if plan.hasNew {
            if plan.videos.copies.isEmpty { return "要把照片导入到这台电脑吗？" }
            return plan.copies.isEmpty ? "要把视频导入到这台电脑吗？" : "要把照片和视频导入到这台电脑吗？"
        }
        if let backup = plan.backup, backup.fileCount > 0 { return "都导进来了，备份里还缺 \(backup.fileCount) 个文件" }
        if plan.cardFiles == 0 && plan.videoCount == 0 { return "卡上没有能导入的照片和视频" }
        if plan.videos.leftOut > 0 { return plan.cardFiles == 0 ? "卡上只有视频，现在不导视频" : "没有新照片，现在不导视频" }
        if plan.goneText != nil { return "以前导入过，可有些电脑上已经找不到了" }
        if plan.owedText != nil { return "以前导入过，可备份还没补全" }
        return hasImported(plan) ? "这张卡上的都导入过了" : "这些目标文件夹里都已经有了"
    }

    @ViewBuilder
    private func details(_ offer: CardImportCenter.Offer) -> some View {
        if let error = offer.error {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(AppPalette.warning)
                .fixedSize(horizontal: false, vertical: true)
        } else if let issue = offer.targetIssue {
            targetIssueView(issue)
        } else if let issue = offer.backupIssue {
            backupIssueView(issue)
        } else if let plan = offer.plan {
            VStack(alignment: .leading, spacing: 10) {
                if plan.hasNew {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(bigCount(plan)).font(.system(size: 22, weight: .semibold)).monospacedDigit()
                        if !plan.copies.isEmpty {
                            Text(fileLine(plan)).font(.callout).foregroundStyle(AppPalette.secondary).monospacedDigit()
                        }
                    }
                    if !plan.videos.copies.isEmpty { row("video", videoLine(plan)) }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        row("folder", destinationText(offer, plan))
                        Spacer(minLength: 4)
                        destinationMenu(offer)
                    }
                }
                if let backup = plan.backup, plan.hasNew || backup.fileCount > 0 {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        row("externaldrive", backupText(backup))
                        Spacer(minLength: 4)
                        backupMenu()
                    }
                }
                notes(plan)
                if let backup = plan.backup, backup.conflicts > 0 {
                    row("exclamationmark.triangle", "\(backup.conflicts) 个（照片按张、视频按个）备份里同名的是别的文件，没法备份（主目标里有）")
                }
                if !plan.backupEnoughSpace, let backup = plan.backup {
                    Label(backupSpaceText(backup), systemImage: "externaldrive.badge.exclamationmark")
                        .foregroundStyle(AppPalette.reject)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if plan.hasNew && !plan.primaryEnoughSpace {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Label(spaceText(plan), systemImage: "externaldrive.badge.exclamationmark")
                            .foregroundStyle(AppPalette.reject)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        // 内置盘放不下：换到外接盘（选完重新出计划）。
                        Button("换个位置…") { center.chooseRoot() }.controlSize(.small)
                    }
                }
                options(offer, plan: plan)
            }
        } else {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(offer.planningNote ?? "数照片和视频、和以前导入过的比对…").foregroundStyle(AppPalette.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    // 前面在忙什么、这张会怎么样。都单独成属性：三元 + 插值写在视图构建器里，Xcode 16 类型检查会超时。

    /// 「导入到 图片 › 20261104（已有 12 个文件，放在一起）」/「导入到 ~/Shoots/婚礼（追加到这个文件夹……）」
    private func destinationText(_ offer: CardImportCenter.Offer, _ plan: CardImporter.Plan) -> String {
        let place = CardImporter.displayPath(plan.destination)
        if case .existing = offer.choice {
            return "导入到 " + place + "（追加到这个已有的文件夹，已有 \(plan.existingInDest) 个文件）"
        }
        if plan.existingInDest > 0 { return "导入到 " + place + "（已有 \(plan.existingInDest) 个文件，放在一起）" }
        return "导入到 " + place
    }

    private func spaceText(_ plan: CardImporter.Plan) -> String {
        let alsoBackup = plan.backup?.sameVolume == true
        var bytes = plan.totalBytes
        if alsoBackup, let backup = plan.backup { bytes += backup.totalBytes }
        let need = BatchStore.sizeText(bytes)
        let free = BatchStore.sizeText(plan.freeBytes ?? 0)
        let what = alsoBackup ? "（连同同一块盘上的备份）" : ""
        let hint = plan.photosAloneFit ? "。光照片放得下：关掉下面的「视频也导入」就能导" : ""
        return "空间不够：要 \(need)\(what)，这块盘只剩 \(free)（还得留 1 GB 余量）\(hint)"
    }

    private func bigCount(_ plan: CardImporter.Plan) -> String {
        plan.copies.isEmpty ? "\(plan.videos.copies.count) 个新视频" : "\(plan.shotCount) 张新照片"
    }

    /// 「8 个视频 · 24 GB，放进里面的「视频」子文件夹」
    private func videoLine(_ plan: CardImporter.Plan) -> String {
        let size = BatchStore.sizeText(plan.videos.bytes)
        let place = "放进里面的「\(CardImporter.videoSubfolder)」子文件夹"
        if plan.copies.isEmpty { return size + "，" + place }
        return "\(plan.videos.copies.count) 个视频 · \(size)，" + place
    }

    /// 「另备份一份到 T7 › 备份 › 20261104（12 个文件，补备份 2 个）」
    private func backupText(_ backup: CardImporter.Plan.Backup) -> String {
        var text = "另备份一份到 " + CardImporter.displayPath(backup.destination)
        var parts: [String] = []
        if !backup.fromPrimary.isEmpty { parts.append("补备份以前导进来的 \(backup.fromPrimary.count) 个文件") }
        if backup.sameVolume { parts.append("和导入位置在同一块盘上，盘坏了两份一起没") }
        if !parts.isEmpty { text += "（" + parts.joined(separator: "；") + "）" }
        return text
    }

    private func backupSpaceText(_ backup: CardImporter.Plan.Backup) -> String {
        let need = BatchStore.sizeText(backup.totalBytes)
        let free = BatchStore.sizeText(backup.freeBytes ?? 0)
        return "备份盘空间不够：要 \(need)，只剩 \(free)（还得留 1 GB 余量）—— 换个备份位置，或者这次不备份"
    }

    /// 备份那一行的「更改」。
    private func backupMenu() -> some View {
        Menu("更改") {
            Button("换个备份位置…") { center.chooseBackupRoot() }
            Button("这次不备份") { center.skipBackupOnce() }
            Divider()
            Button("以后不备份") { center.setBackupEnabled(false) }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.callout)
    }

    /// 开着备份、备份盘不在：说清楚，插上、换位置或者这次不备份（不悄悄只导一份）。
    private func backupIssueView(_ issue: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(issue, systemImage: "externaldrive.badge.xmark")
                .foregroundStyle(AppPalette.warning)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("换个备份位置…") { center.chooseBackupRoot() }
                Button("这次不备份") { center.skipBackupOnce() }
                Button("以后不备份") { center.setBackupEnabled(false) }
            }
            .controlSize(.small)
        }
    }

    /// 「更改」：换导入位置（记住）/ 这次导进已有的文件夹 / 改回去。
    private func destinationMenu(_ offer: CardImportCenter.Offer) -> some View {
        let oneOff = offer.choice != .saved
        let customRoot = center.settings.root != nil
        return Menu("更改") {
            Button("换个导入位置…（以后都导到那里）") { center.chooseRoot() }
            Button("这次导进一个已有的文件夹…") { center.chooseExistingFolder() }
            if oneOff || customRoot { Divider() }
            if oneOff { Button("这次也按平常的位置导") { center.useSaved() } }
            if customRoot { Button("以后导到「图片」") { center.resetRoot() } }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.callout)
    }

    /// 记住的导入位置不在（外接盘没插上 / 文件夹没了 / 写不进去）：说清楚，让用户自己选，不悄悄换回系统盘。
    private func targetIssueView(_ issue: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(issue, systemImage: "externaldrive.badge.xmark")
                .foregroundStyle(AppPalette.warning)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("换个位置…") { center.chooseRoot() }
                Button("这次导到「图片」") { center.usePicturesOnce() }
                Button("这次导进一个已有的文件夹…") { center.chooseExistingFolder() }
            }
            .controlSize(.small)
        }
    }

    /// 前面有卡在导、或者有卡排着队：这张排在后面。
    private var queuesBehind: Bool { !videosOnly && (store.importing || !center.pending.isEmpty) }
    /// 在分析（而且没有排队的卡）：可以「停下分析并导入」。
    private var stopsAnalysis: Bool { store.isRunning && store.analyzing && center.pending.isEmpty && !videosOnly }
    /// 只有视频要导：走后台，不用等、不用停下分析。
    private var videosOnly: Bool { center.offer?.plan.map { !$0.hasPhotoWork && $0.hasVideoWork } ?? false }
    /// 在做别的事（导出、VLM）：等它做完，或者自己点「停下当前任务」。
    private var blockedByOtherTask: Bool { store.isRunning && !queuesBehind && !store.analyzing && !videosOnly }

    private var busyText: String {
        let what = store.progressText.isEmpty ? "处理中" : store.progressText
        if queuesBehind { return "正在导入另一张卡（\(what)），这张排在它后面，导完接着导" }
        if store.analyzing { return "\(what)。停下分析没关系：已分析的下次直接复用，导完会一起分析" }
        return "正在处理别的任务（\(what)），做完才能导入"
    }

    private func importTitle(_ plan: CardImporter.Plan?) -> String {
        // 只是补备份（照片、视频都在导入位置里了）。
        if let plan, !plan.hasNew, let files = plan.backup?.fileCount, files > 0 { return "补备份 \(files) 个文件" }
        let count = plan?.countText ?? "0 张"
        if queuesBehind { return "排队导入 \(count)" }
        if stopsAnalysis { return "停下分析并导入 \(count)" }
        return "导入 \(count)"
    }

    private func fileLine(_ plan: CardImporter.Plan) -> String {
        let files = plan.copies.count
        let raw = plan.rawCount
        var parts: [String] = []
        if files != plan.shotCount { parts.append("\(files) 个文件") }
        if raw > 0 && raw < files { parts.append("RAW \(raw) · JPG 等 \(files - raw)") } else if raw == files { parts.append("全是 RAW") }
        parts.append(BatchStore.sizeText(plan.photoBytes))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func notes(_ plan: CardImporter.Plan) -> some View {
        // 卡上有读不出来的地方：放最前面、橙色 —— 照片可能比上面数的多（卡坏了一块的样子）。
        if let problems = plan.scanProblemText {
            Label {
                Text(problems + "，那里的照片导不进来。先别格式化这张卡").fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(AppPalette.warning)
            }
            .font(.callout)
        }
        // 导不了的视频（P2、CinemaDNG、不认识的位置）：和读不出来的一样用橙色放前面 —— 看着像全导进来了，一格式化就没了。
        if let outside = plan.outsideVideosText {
            Label {
                Text(outside + "。格式化之前" + CardImporter.copyWholeText(plan.videos.outsideTops)).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(AppPalette.warning)
            }
            .font(.callout)
        }
        dangers(plan)
        if let issue = plan.videos.folderIssue {
            row("exclamationmark.triangle", issue + "。把它改个名或挪走再导，不然只有照片导得进去")
        }
        if hasImported(plan) {
            row("checkmark.circle", skippedText(plan))
        }
        // 勾了重导、以前导到的文件夹还在、却不是这次的目标：照着「补备份」的提醒来的话，这样会整张再导一份。
        if let elsewhere = plan.reimportElsewhere {
            VStack(alignment: .leading, spacing: 4) {
                row("exclamationmark.triangle", reimportElsewhereText(elsewhere))
                Button("改成导进那个文件夹") { center.useExistingFolder(elsewhere) }
                    .controlSize(.small)
                    .padding(.leading, 24)
            }
        }
        if plan.skippedInDest > 0 {
            row("equal.circle", "\(plan.skippedInDest) 张目标文件夹里已经有一模一样的，不再复制")
        }
        if plan.pairedShots > 0 {
            row("link", "\(plan.pairedShots) 张和目标里同名的 RAW / JPG 是同一帧（拍摄时间、机身序列号都对得上），" +
                "补到它旁边、用一样的名字，配成一对")
        }
        if plan.renamedShots > 0 {
            // 别用 textformat.abc：中文系统下这个符号画成「甲乙丙」。
            row("pencil", renamedText(plan))
        }
        if plan.videos.skippedInDest > 0 {
            row("equal.circle", "\(plan.videos.skippedInDest) 个视频「\(CardImporter.videoSubfolder)」里已经有一模一样的，不再复制")
        }
        if plan.videos.renamed > 0 {
            row("pencil", renamedVideosText(plan))
        }
        if plan.videos.leftOut > 0 {
            row("video.slash", "\(plan.videos.leftOut) 个视频这次不导入（下面的「视频也导入」关着），格式化之前记得自己拷")
        }
        if let other = plan.otherFilesText {
            row("doc.questionmark", "卡上还有 " + other)
        }
    }

    /// 格式化之前要知道的：这张卡上的可能是唯一一份。
    @ViewBuilder
    private func dangers(_ plan: CardImporter.Plan) -> some View {
        if let gone = plan.goneText {
            warningRow(gone + "——卡上这份可能是唯一一份。要重新导就勾下面「以前导入过的也再导一遍」")
        }
        if let owed = plan.owedText {
            warningRow(owed + "。要补：开着「同时备份」、勾下面「以前导入过的也再导一遍」，导进原来那个文件夹")
        }
        if let empty = plan.emptyFilesText { warningRow(empty + "。先别格式化这张卡") }
        if let stray = plan.strayPhotosText { warningRow(stray + "。格式化之前自己拷出来") }
    }

    private func warningRow(_ text: String) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(AppPalette.warning)
        }
        .font(.callout)
    }

    private func hasImported(_ plan: CardImporter.Plan) -> Bool {
        plan.skippedImported > 0 || plan.videos.skippedImported > 0
    }

    /// 「12 张、3 个视频以前导入过（在 图片 › 20261001），这次跳过」
    private func skippedText(_ plan: CardImporter.Plan) -> String {
        var counts: [String] = []
        if plan.skippedImported > 0 { counts.append("\(plan.skippedImported) 张") }
        if plan.videos.skippedImported > 0 { counts.append("\(plan.videos.skippedImported) 个视频") }
        let what: String = counts.joined(separator: "、")
        let place: String = previousText(plan)
        return "\(what)以前导入过\(place)，这次跳过"
    }

    private func renamedVideosText(_ plan: CardImporter.Plan) -> String {
        let example = plan.videos.renamedExample ?? "C0001_2.MP4"
        return "\(plan.videos.renamed) 个视频和「\(CardImporter.videoSubfolder)」里别的文件重名，改名导入（如 \(example)）"
    }

    /// 「视频也导入（8 个 · 24 GB）」—— 放到哪上面那一行说了。
    private func videoToggleText(_ plan: CardImporter.Plan) -> String {
        let size = BatchStore.sizeText(plan.videos.newBytes)
        return "视频也导入（\(plan.videos.newCount) 个 · \(size)）"
    }

    /// 「RAW+JPG 还是一对」只对卡上本来就成对、一起改名的那些成立；RAW、JPG 分卡存又认不准是不是同一帧的，
    /// 改了名就和目标里那一半拆开了，要照实说。
    private func renamedText(_ plan: CardImporter.Plan) -> String {
        let example = plan.renamedExample ?? "IMG_0001_2"
        var text = "\(plan.renamedShots) 张和目标里别的照片重名，改名导入（如 \(example)）"
        if plan.renamedWithPair > 0 {
            text += plan.renamedWithPair == plan.renamedShots ? "，RAW+JPG 一起改，还是一对" : "，同一张的 RAW+JPG 一起改，还是一对"
        }
        if plan.unconfirmedHalves > 0 {
            text += "；其中 \(plan.unconfirmedHalves) 张目标里有同名的 RAW / JPG，但文件头读不全（拍摄时间或机身序列号），" +
                "认不准是不是同一帧，没配成一对，会多出一张"
        }
        return text
    }

    /// 「这些照片以前导到了 图片 › 20261103：勾着重导会在上面这个新文件夹里再复制一份……」
    private func reimportElsewhereText(_ folder: URL) -> String {
        let before = CardImporter.displayPath(folder)
        return "这些照片以前导到了 \(before)：勾着「以前导入过的也再导一遍」会在上面这个新文件夹里再复制一份（备份也一样），" +
            "不是补备份。要补原来那份备份，改成导进那个文件夹 —— 已经在那里的不会重复复制"
    }

    private func previousText(_ plan: CardImporter.Plan) -> String {
        guard let first = plan.previousFolders.first else { return "" }
        let more = plan.previousFolders.count > 1 ? " 等" : ""
        // 以前导到的文件夹已经删了 / 挪走了：「都导入过了」读着像没事，其实电脑上已经没有了。
        // 在一块现在没插上的盘上：那是盘没插，不是删了（别催人重导一份到系统盘）。
        let gone = plan.previousVolumeOffline.map { "，那块盘「\($0)」现在没插上" }
            ?? (plan.previousFolderGone ? "，那个文件夹已经不在了，要重新导就勾下面" : "")
        return "（在 \(CardImporter.displayPath(URL(fileURLWithPath: first)))\(more)\(gone)）"
    }

    private func row(_ icon: String, _ text: String) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: icon).foregroundStyle(AppPalette.secondary)
        }
        .font(.callout)
    }

    @ViewBuilder
    private func options(_ offer: CardImportCenter.Offer, plan: CardImporter.Plan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !plan.copies.isEmpty && plan.enoughSpace {
                Toggle("导入完直接开始分析", isOn: $analyzeAfter)
            }
            if plan.videos.newCount > 0 {
                Toggle(videoToggleText(plan), isOn: Binding(
                    get: { plan.videos.included },
                    set: { center.setImportVideos($0) }))
                    .help("放进导入位置里的「视频」子文件夹。照片先导完、先打开，视频在后台接着导，同样校验、绝不覆盖；开着备份也备份一份。记住这个选择，以后插卡照它来")
            }
            // 第二份备份（Photo Mechanic 的 Secondary、Lightroom 的「Make a Second Copy To」）。
            if plan.hasNew || plan.backup != nil || plan.owedText != nil {
                Toggle("同时备份一份到另一块盘", isOn: Binding(
                    get: { center.settings.backupOn && !offer.skipBackup },
                    set: { center.setBackupEnabled($0) }))
                    .help("主目标那份校验过以后再写一份到备份盘：同样校验、绝不覆盖。备份盘出问题不影响主目标，导完照实说")
            }
            if plan.hasWork {
                Toggle("导完推出存储卡", isOn: Binding(
                    get: { center.settings.ejectOn },
                    set: { center.setEjectAfter($0) }))
                    .help("照片和视频全部导完、从盘上重读核对过、一点问题都没有才推出；有没导进来的就留着。记住这个选择")
            }
            if hasImported(plan) || offer.includeImported {
                Toggle("以前导入过的也再导一遍", isOn: Binding(
                    get: { offer.includeImported },
                    set: { center.replan(includeImported: $0) }))
                    .help("比如以前导到的文件夹已经删了。导进同一个文件夹时，内容一模一样的还是不会重复复制")
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private func footer(_ offer: CardImportCenter.Offer) -> some View {
        let canImport = offer.plan.map { ($0.hasWork) && $0.enoughSpace } ?? false
        // 前面有卡在导 / 排着队：排在后面。在分析：「停下分析并导入」。别的任务（导出、VLM）：等它，或自己停。
        if canImport && !videosOnly && (store.isRunning || !center.pending.isEmpty) {
            HStack(spacing: 8) {
                Image(systemName: "hourglass").foregroundStyle(AppPalette.warning)
                Text(busyText)
                    .font(.callout).foregroundStyle(AppPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if blockedByOtherTask {
                    Button("停下当前任务") { store.cancel() }.controlSize(.small)
                }
            }
        }
        // 一行放得下就一行；带视频时按钮上的字长，放不下就把那句说明挪到上面一行，别把按钮截成「3 张 + 1…」。
        ViewThatFits(in: .horizontal) {
            HStack {
                safetyNote.fixedSize()
                Spacer()
                footerButtons(offer, canImport: canImport)
            }
            VStack(alignment: .leading, spacing: 8) {
                safetyNote
                HStack {
                    Spacer()
                    footerButtons(offer, canImport: canImport)
                }
            }
        }
    }

    /// 插卡时最让人放心的这句：以前是 .caption + 系统三级灰，2.20:1（UX-12）。hintText = 11pt + 主题的二级字（每套 ≥ 4.5:1）。
    private var safetyNote: some View {
        Text("只复制，不会删除或改动存储卡上的任何文件")
            .hintText()
    }

    @ViewBuilder
    private func footerButtons(_ offer: CardImportCenter.Offer, canImport: Bool) -> some View {
        if canImport {
            Button("不导入") { center.dismiss() }
                .keyboardShortcut(.cancelAction)
                .fixedSize()
            Button(importTitle(offer.plan)) {
                onImport()
                center.confirm(analyzeAfter: analyzeAfter)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.accentProminent)
            .disabled(blockedByOtherTask)
            .fixedSize()
        } else {
            Button(offer.planning ? "不导入" : "好") { center.dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }
}

// MARK: - 离屏快照

/// LABELGUI_DATA_DIR=<临时> LabelGUI --card-ui <card_dir> <out.png> --dest <dir> [--reimport] [--running | --importing]
///   [--planning] [--free-bytes N] [--name 卷名]
/// 用假卡读出真的计划，把确认框画成 PNG（界面不能开）。--running = 假装正在分析；--importing = 假装在导另一张卡；
/// --planning = 还在读卡；--free-bytes = 假装目标盘只剩这么多；--no-videos = 「视频也导入」关着。
/// --dest 也可以换成 --dest-root <根目录>（记住的导入位置，按今天建 yyyyMMdd；不在 = 画「导入位置找不到」）
/// 或 --into-existing <已有文件夹>（这次导进已有的文件夹）—— 只在内存里，不写设置文件。
/// --backup <备份根目录>：开着第二份备份（--backup-free-bytes N 假装备份盘只剩这么多）。
/// --via-replan：走确认框自己的 CardImportCenter.replan（后台找目标、出计划）再画；再加 --then-into-previous =
/// 接着点「改成导进那个文件夹」（勾了重导、以前导到的文件夹还在时那一行的按钮）。
enum CardImportSnapshot {
    @MainActor
    static func run(flagIndex: Int) -> Never {
        let args = CommandLine.arguments
        func option(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), args.count > i + 1 else { return nil }
            return args[i + 1]
        }
        guard args.count > flagIndex + 2,
              option("--dest") != nil || option("--dest-root") != nil || option("--into-existing") != nil else {
            print("用法: --card-ui <card_dir> <out.png> --dest <dir>（或 --dest-root <dir> / --into-existing <dir>）")
            exit(1)
        }
        CollageCLI.requireIsolatedDataDir("--card-ui")
        NSApplication.shared.setActivationPolicy(.prohibited)
        let card = URL(fileURLWithPath: args[flagIndex + 1])
        let out = URL(fileURLWithPath: args[flagIndex + 2])
        let store = BatchStore(dataDir: appDataDir, pythonRoot: appConfig.resolvedPythonRoot(dataDir: appDataDir))
        let center = CardImportCenter(store: store)
        let volume = CardImporter.Volume(root: card, name: option("--name") ?? "EOS_DIGITAL", uuid: nil)
        var offer = CardImportCenter.Offer(volume: volume)
        // 导到哪：和界面一样算（设置只在内存里，不写数据目录）。
        var settings = CardImporter.DestinationSettings()
        if let root = option("--dest-root") { settings.root = CardImporter.savedFolder(for: URL(fileURLWithPath: root)) }
        if let backupRoot = option("--backup") {
            settings.backup = CardImporter.savedFolder(for: URL(fileURLWithPath: backupRoot))
            settings.backupEnabled = true
        }
        if args.contains("--no-videos") { settings.importVideos = false }
        center.settings = settings
        let target: CardImporter.Target
        if let destPath = option("--dest") {
            target = CardImporter.Target(destination: URL(fileURLWithPath: destPath), mustExist: nil, appending: false, issue: nil)
        } else if let existing = option("--into-existing") {
            offer.choice = .existing(URL(fileURLWithPath: existing))
            target = CardImporter.target(settings: settings, choice: offer.choice)
        } else {
            target = CardImporter.target(settings: settings, choice: .saved)
        }
        offer.targetIssue = target.issue
        let backupTarget = CardImporter.backupTarget(settings: settings, primary: target)
        offer.backupIssue = target.issue == nil ? backupTarget?.issue : nil
        if args.contains("--via-replan") {
            // 走确认框自己那条路（CardImportCenter.replan：后台找目标、出计划），而不是这里直接算 ——
            // 验证界面上「更改」之后重读的结果。只能配 --dest-root / --into-existing（--dest 是测试专用的直给目标）。
            var start = CardImportCenter.Offer(volume: volume)
            start.choice = offer.choice
            center.offer = start
            center.replan(includeImported: args.contains("--reimport"))
            let deadline = Date().addingTimeInterval(60)
            while center.offer?.planning == true, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            // --then-into-previous：再点「改成导进那个文件夹」（勾了重导、以前导到的文件夹还在时那一行的按钮），重读完再画。
            if args.contains("--then-into-previous"), let folder = center.offer?.plan?.reimportElsewhere {
                center.useExistingFolder(folder)
                while center.offer?.planning == true, Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                }
            }
            offer = center.offer ?? start
        } else if !args.contains("--planning"), target.issue == nil, backupTarget?.issue == nil {
            do {
                offer.plan = try CardImporter.plan(source: card, destination: target.destination, mustExist: target.mustExist,
                                                   backup: backupTarget,
                                                   ledger: .load(from: appDataDir.appendingPathComponent(CardImporter.ledgerFileName)),
                                                   includeImported: args.contains("--reimport"),
                                                   includeVideos: settings.videosOn)
                offer.includeImported = args.contains("--reimport")
            } catch {
                offer.error = "读不了这张卡：\(error.localizedDescription)"
            }
        }
        // --free-bytes N：假装目标盘只剩 N 字节（看「空间不够」那一行）。
        if let free = option("--free-bytes").flatMap(Int64.init) { offer.plan?.freeBytes = free }
        if let free = option("--backup-free-bytes").flatMap(Int64.init) {
            // 测试机上备份和导入位置总在同一块盘：假装是两块，才看得到「备份盘空间不够」那一行。
            offer.plan?.backup?.sameVolume = false
            offer.plan?.backup?.freeBytes = free
        }
        center.offer = offer
        if args.contains("--running") {
            store.isRunning = true
            store.analyzing = true
            store.progressText = "分析中 120/400"
        }
        if args.contains("--importing") {
            store.isRunning = true
            store.importing = true
            store.progressText = "导入中 120/624 个文件 · 3.1 GB/18.4 GB"
        }
        // 和 ContentView 里的真 sheet 挂同一个修饰（themedSheet，TA-04）：以前垫的是系统窗口灰。
        let view = CardImportSheet(center: center, store: store)
            .themedSheet()
        let host = NSHostingView(rootView: view.appTheme())
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = ThemeCenter.shared.appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        // LABELGUI_THEME_THEN：画完换主题再截（和 --batch-ui / --app-ui 同一个；以前这里不接，「从石墨切过来」截的还是石墨）。
        if ThemeCenter.switchForSnapshot(window: window) {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(3))
            host.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]), (try? data.write(to: out)) != nil else {
            print("写不出 \(out.path)")
            exit(1)
        }
        if let plan = offer.plan { print(CardImportCLI.describe(plan)) }
        if let issue = offer.targetIssue { print("导入位置有问题：\(issue)") }
        if let issue = offer.backupIssue { print("备份位置有问题：\(issue)") }
        print("确认框快照 \(Int(size.width))x\(Int(size.height)) · \(out.path)")
        exit(0)
    }
}

// MARK: - 排队自检

/// LABELGUI_DATA_DIR=<临时> LabelGUI --card-queue-selftest <cardA> <cardB> --dest <dir>
/// 两张假卡走 CardImportCenter 的确认 / 排队 / 停下分析（界面上点不到，只能这样验）：
/// 1. A 导完、正在分析时确认 B →「停下分析并导入」：B 导完、再分析一次；
/// 2. A 还在导时又确认 B → B 排在后面：A 导完先不分析，B 导完只分析一次。
/// 3–5. 后面那张读不了 / 没有新照片 / 不要分析；6–10. 视频在后台导：照片优先、只有视频的卡不停分析、拔卡、退出、同时又导照片。
/// 每一拍都像 BatchView 闲着时那样，有导完的就打开。
enum CardImportQueueSelftest {
    /// 假的「推出存储卡」记下推了哪几张（在后台线程上叫的）。
    private final class EjectLog: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        var names: [String] { lock.withLock { list } }
        func add(_ name: String) { lock.withLock { list.append(name) } }
    }

    @MainActor
    static func run(flagIndex: Int) -> Never {
        let args = CommandLine.arguments
        guard let destIndex = args.firstIndex(of: "--dest"), args.count > destIndex + 1 else {
            print("用法: --card-queue-selftest <cardA> <cardB> --dest <dir>")
            exit(2)
        }
        CollageCLI.requireIsolatedDataDir("--card-queue-selftest")
        let cardA = URL(fileURLWithPath: args[flagIndex + 1]).standardizedFileURL
        let cardB = URL(fileURLWithPath: args[flagIndex + 2]).standardizedFileURL
        let root = URL(fileURLWithPath: args[destIndex + 1]).standardizedFileURL
        let ledgerURL = appDataDir.appendingPathComponent(CardImporter.ledgerFileName)
        let store = BatchStore(dataDir: appDataDir, pythonRoot: appConfig.resolvedPythonRoot(dataDir: appDataDir))
        let center = CardImportCenter(store: store)
        var analysisStarts = 0
        let watch = store.$analyzing.sink { if $0 { analysisStarts += 1 } }
        var ok = true
        func expect(_ cond: Bool, _ what: String) {
            print((cond ? "  ok   " : "  FAIL ") + what)
            if !cond { ok = false }
        }
        // 和 BatchView 一样：每导完（或没导成）一张的那一刻看要不要打开 —— 而且是同步地看，比排队的下一张
        // 先跑（BatchView 的 onChange 实测就是这个顺序，审查发现的那个坑就出在这个顺序上）。
        let openWatch = store.$importCompletions.dropFirst().sink { _ in
            store.openFinishedImportIfReady(userBusy: false)
        }
        func spin(until done: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(300)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                if done() { return true }
            }
            return false
        }
        /// includeImported：几轮导进不同的文件夹，账本里已经有了，默认按「以前导入过的也再导一遍」出计划。
        func offer(_ card: URL, into dest: URL, includeImported: Bool = true) {
            guard let plan = try? CardImporter.plan(source: card, destination: dest,
                                                    ledger: .load(from: ledgerURL), includeImported: includeImported,
                                                    includeVideos: true) else {
                print("读不了 \(card.path)")
                exit(1)
            }
            center.offer = CardImportCenter.Offer(volume: CardImporter.Volume(root: card, name: card.lastPathComponent, uuid: nil),
                                                  plan: plan)
        }
        func fileCount(_ dir: URL) -> Int {
            (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.filter { !$0.hasPrefix(".") }.count ?? 0
        }
        func photoCount(_ card: URL) -> Int {
            let e = FileManager.default.enumerator(at: card.appendingPathComponent("DCIM"), includingPropertiesForKeys: nil)
            var n = 0
            while let url = e?.nextObject() as? URL {
                if CardImporter.photoExtensions.contains(url.pathExtension.lowercased()) { n += 1 }
            }
            return n
        }
        let expected = photoCount(cardA) + photoCount(cardB)
        let lane = store.videoLane
        let allDone = {
            center.pending.isEmpty && !store.isRunning && !store.importing && store.finishedImport == nil && !lane.isExporting
        }
        /// 打开的是不是这个文件夹（/tmp 和 /private/tmp 是同一个，解析软链接再比）。
        func opened(_ dir: URL) -> Bool {
            store.photoDir?.resolvingSymlinksInPath().path == dir.resolvingSymlinksInPath().path
        }

        // 视频在后台导的那条线（CardImportJobs.swift）。视频是稀疏文件：造得快，拷的时候照样一字节一字节读写校验。
        func clips(_ name: String, photosFrom: URL?, megabytes: [UInt64]) -> URL {
            let card = root.appendingPathComponent(name), fm = FileManager.default
            let folder = card.appendingPathComponent("DCIM/100_PANA")
            do {
                if let photosFrom { try fm.copyItem(at: photosFrom, to: card) }
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                for (i, size) in megabytes.enumerated() {
                    let url = folder.appendingPathComponent("\(name)_\(i).MP4")
                    try Data("\(name) \(i)".utf8).write(to: url)
                    let handle = try FileHandle(forWritingTo: url)
                    try handle.truncate(atOffset: size << 20)
                    try handle.close()
                }
            } catch {
                print("造不出假卡 \(name)：\(error)")
                exit(1)
            }
            return card
        }
        func videoNames(_ dir: URL) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent(CardImporter.videoSubfolder).path)) ?? []).sorted()
        }
        func videoCases() {
            print("情形 6：带视频的卡在导，又确认 B —— 照片都导完才轮到视频；都核对过才推出卡")
            let ejected = EjectLog()
            store.cardEjector = { url in ejected.add(url.lastPathComponent); return nil }
            center.settings.ejectAfter = true
            store.cardsDone = []
            store.importNotice = nil
            let dir = root.appendingPathComponent("video")
            let cardV = clips("cardV", photosFrom: cardA, megabytes: [60, 60, 60])
            let before = analysisStarts
            var photosWhenVideosBegan: Int?, ejectedWhenVideosBegan = 0
            let began = lane.$current.sink { now in
                guard now != nil, photosWhenVideosBegan == nil else { return }
                photosWhenVideosBegan = fileCount(dir)
                ejectedWhenVideosBegan = ejected.names.filter { $0 == "cardV" }.count
            }
            offer(cardV, into: dir)
            center.confirm(analyzeAfter: true)
            offer(cardB, into: dir)
            center.confirm(analyzeAfter: true)
            expect(spin(until: { allDone() && !store.cardsDone.contains { $0.eject == .working } }), "都跑完了")
            began.cancel()
            expect((photosWhenVideosBegan ?? 0) >= expected, "视频开始导的时候，两张卡的照片都到了（\(photosWhenVideosBegan ?? -1)/\(expected)）")
            expect(videoNames(dir) == ["cardV_0.MP4", "cardV_1.MP4", "cardV_2.MP4"], "视频都导进来了（\(videoNames(dir))）")
            expect(analysisStarts - before == 1 && opened(dir), "打开了、分析了一次（\(analysisStarts - before) 次）")
            expect(store.cardsDone.count == 2 && store.cardsDone.allSatisfy { $0.safe && $0.eject == .done && $0.text.hasSuffix("可以格式化了") },
                   "两张卡各说一句可以格式化了（\(store.cardsDone.map(\.text))）")
            expect(ejected.names.count == 2 && Set(ejected.names) == [cardB.lastPathComponent, "cardV"] && ejectedWhenVideosBegan == 0,
                   "两张都推出了一次，cardV 是视频也导完才推的（\(ejected.names)）")
            // 防睡眠在任务的 defer 里放，比收尾那一下晚一拍：等它。
            expect(spin(until: { store.longTasks.active.isEmpty }) && store.videoPercent == nil, "页签上的百分比收了、防睡眠放了")

            print("情形 7：正在分析时确认只有视频的卡 —— 不停下分析、不占顶栏")
            center.settings.ejectAfter = false
            store.cardsDone = []
            let cardW = clips("cardW", photosFrom: nil, megabytes: [20])
            let dirW = root.appendingPathComponent("videoOnly")
            store.isRunning = true      // 假装顶栏正忙（真分析一眨眼就完）
            offer(cardW, into: dirW)
            center.confirm(analyzeAfter: true)
            expect(center.pending.isEmpty && lane.isExporting && !store.importing, "没排队，直接在后台导")
            expect(spin(until: { !lane.isExporting }) && store.isRunning && !store.cancelRequested, "导完了，顶栏那件事一直在跑、没被叫停")
            store.isRunning = false
            expect(videoNames(dirW) == ["cardW_0.MP4"] && opened(dir), "视频导进来了，没切走打开的文件夹")
            expect(store.cardsDone.first?.text.contains("1 个视频导到了") == true && store.cardsDone.first?.eject == CardImporter.CardDone.Eject.none,
                   "说了导到哪；没勾推出就不推（\(store.cardsDone.first?.text ?? "-")）")
            store.cardEjector = { _ in "正忙" }
            if let id = store.cardsDone.first?.id { store.ejectCard(id) }
            expect(spin(until: { store.cardsDone.first?.eject == .failed("正忙") }), "推不出来说原因")
            store.cardEjector = { _ in nil }
            if let id = store.cardsDone.first?.id { store.ejectCard(id) }
            expect(spin(until: { store.cardsDone.first?.eject == .done }), "再点一次推出去了")

            print("情形 8：视频导到一半卡被拔了，再插一次补齐")
            store.cardsDone = []
            store.importNotice = nil
            let cardX = clips("cardX", photosFrom: nil, megabytes: [40, 400, 400])
            let dirX = root.appendingPathComponent("pulled")
            offer(cardX, into: dirX)
            center.confirm(analyzeAfter: true)
            expect(lane.holds(cardX), "正在导的卡不会再弹一次框")
            expect(spin(until: { videoNames(dirX).contains("cardX_0.MP4") }), "头一个视频导完了")
            store.cardUnmounted(cardX)
            expect(!lane.holds(cardX), "拔了以后同一个位置再插上一张，照样要问")
            expect(spin(until: { !lane.isExporting }), "停下了")
            let afterPull = videoNames(dirX)
            expect(afterPull.first == "cardX_0.MP4" && afterPull.count < 3 && !afterPull.contains { $0.hasPrefix(".") }, "没留半截（\(afterPull)）")
            expect(store.cardsDone.isEmpty && (store.importNotice ?? "").contains("被拔掉了") && (store.importNotice ?? "").contains("先别格式化"),
                   "提醒先别格式化（\(store.importNotice ?? "-")）")
            offer(cardX, into: dirX, includeImported: false)
            center.confirm(analyzeAfter: true)
            expect(spin(until: { !lane.isExporting }) && videoNames(dirX) == ["cardX_0.MP4", "cardX_1.MP4", "cardX_2.MP4"], "再插一次补齐（\(videoNames(dirX))）")
            expect(store.cardsDone.count == 1 && store.cardsDone[0].safe, "这回可以格式化了")

            print("情形 10：后台在导视频，又插一张卡导照片 —— 照片不用等，两边都记进同一本账")
            let dirU = root.appendingPathComponent("both")
            let cardU = clips("cardU", photosFrom: nil, megabytes: [10, 10, 10, 10, 600, 10, 10])
            offer(cardU, into: dirU)
            center.confirm(analyzeAfter: true)
            expect(spin(until: { videoNames(dirU).contains("cardU_1.MP4") }), "视频导着")
            try? Data("新照片".utf8).write(to: cardC.appendingPathComponent("DCIM/100_NEW_1.JPG"))
            offer(cardC, into: dirU)
            center.confirm(analyzeAfter: false)
            expect(store.importing, "照片马上开始导，没排在视频后面")
            expect(spin(until: allDone), "两边都导完")
            let ledger = CardImporter.Ledger.load(from: ledgerURL)
            for (card, count) in [(cardU, 7), (cardC, 0)] {
                let again = try? CardImporter.plan(source: card, destination: root.appendingPathComponent("elsewhere"), ledger: ledger,
                                                   includeImported: false, includeVideos: true)
                expect(again?.hasNew == false && (again?.videos.skippedImported ?? -1) == count,
                       "\(card.lastPathComponent) 的都记在账上（还剩 \(again?.fileCount ?? -1) 个没导）")
            }

            print("情形 9：退出时后台在导一张、排着一张：都停下、都提醒")
            store.importNotice = nil
            let dirY = root.appendingPathComponent("quit")
            let cardY = clips("cardY", photosFrom: nil, megabytes: [400, 400]), cardZ = clips("cardZ", photosFrom: nil, megabytes: [10])
            offer(cardY, into: dirY)
            center.confirm(analyzeAfter: true)
            offer(cardZ, into: dirY)
            center.confirm(analyzeAfter: true)
            expect(lane.waiting.count == 1, "一次只导一张")
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            lane.cancelExport()
            expect(spin(until: { !lane.isExporting }) && !videoNames(dirY).contains { $0.hasPrefix(".") || $0.hasPrefix("cardZ") }, "停下了、没留半截（\(videoNames(dirY))）")
            expect((store.importNotice ?? "").contains("cardY") && (store.importNotice ?? "").contains("cardZ"), "两张都提醒了（\(store.importNotice ?? "-")）")
        }

        print("情形 1：A 导完正在分析，确认 B（停下分析并导入）")
        let stopDir = root.appendingPathComponent("stop")
        let before0 = analysisStarts
        offer(cardA, into: stopDir)
        center.confirm(analyzeAfter: true)
        // 数「开始过几次」而不是看 analyzing：照片解不开时分析一眨眼就完，轮询会错过（发布版上就错过过）。
        expect(spin { analysisStarts > before0 }, "A 导完自动打开、开始分析")
        let before1 = analysisStarts
        // 分析还在跑就走「停下分析并导入」，已经跑完就直接导 —— 两条路最后的样子一样，只把走了哪条打出来。
        print(store.analyzing ? "  （分析还在跑：停下分析并导入）" : "  （分析已经跑完：直接导入）")
        offer(cardB, into: stopDir)
        center.confirm(analyzeAfter: true)
        expect(spin(until: allDone), "B 导完、分析跑完")
        expect(fileCount(stopDir) == expected, "A、B 都在 stop/（\(fileCount(stopDir))/\(expected) 个文件）")
        expect(analysisStarts - before1 == 1, "B 导完又分析了一次（\(analysisStarts - before1) 次）")
        expect(store.progressText.hasPrefix("完成"), "最后那次分析跑完了（\(store.progressText)）")
        expect(opened(stopDir), "打开的是 stop/（\(store.photoDir?.path ?? "-")）")

        print("情形 2：A 还在导，又确认 B（排在后面）")
        let queueDir = root.appendingPathComponent("queue")
        let before2 = analysisStarts
        offer(cardA, into: queueDir)
        center.confirm(analyzeAfter: true)
        offer(cardB, into: queueDir)
        center.confirm(analyzeAfter: true)
        expect(store.importing && center.pending.count == 1, "B 排在 A 后面")
        expect(spin(until: allDone), "两张都导完、分析跑完")
        expect(fileCount(queueDir) == expected, "A、B 都在 queue/（\(fileCount(queueDir))/\(expected) 个文件）")
        expect(analysisStarts - before2 == 1, "只在最后分析了一次（\(analysisStarts - before2) 次）")
        expect(opened(queueDir), "打开的是 queue/（\(store.photoDir?.path ?? "-")）")

        // 后面那张没导成 / 没东西可导 / 不要分析：前面导完的那批照样要打开、分析（审查发现以前会没人管）。
        func tailCase(_ title: String, _ name: String, second: (URL) -> Void, extra: (() -> Void)? = nil) {
            print(title)
            let dir = root.appendingPathComponent(name)
            let before = analysisStarts
            offer(cardA, into: dir)
            center.confirm(analyzeAfter: true)
            second(dir)
            extra?()
            expect(spin(until: allDone), "都跑完了")
            expect(opened(dir), "前面那批的文件夹打开了（\(store.photoDir?.path ?? "-")）")
            expect(analysisStarts - before == 1, "分析了一次（\(analysisStarts - before) 次）")
            expect(store.progressText.hasPrefix("完成"), "分析跑完了（\(store.progressText)）")
        }
        let cardC = root.appendingPathComponent("cardC")
        try? FileManager.default.copyItem(at: cardB, to: cardC)
        let lockedDCIM = cardC.appendingPathComponent("DCIM")
        if getuid() != 0 {
            tailCase("情形 3：后面那张卡读不了", "failB", second: { dir in
                offer(cardC, into: dir)
                center.confirm(analyzeAfter: true)
            }, extra: {
                // 确认之后、轮到它之前，卡变得读不了（坏卡 / 没权限）。
                try? FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: lockedDCIM.path)
            })
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDCIM.path)
            expect((store.importNotice ?? "").contains("cardC"), "提醒里说了 cardC 没导")
        }
        tailCase("情形 4：后面那张没有新照片（同一张卡又点了一次导入）", "zeroB", second: { dir in
            offer(cardA, into: dir, includeImported: false)
            center.confirm(analyzeAfter: true)
        })
        tailCase("情形 5：后面那张没勾「导完分析」", "noAnalyzeB", second: { dir in
            offer(cardB, into: dir)
            center.confirm(analyzeAfter: false)
        })
        if let notice = store.importNotice { print("  导入提醒：\(notice)") }
        videoCases()
        withExtendedLifetime(watch) {}
        withExtendedLifetime(openWatch) {}
        print(ok ? "排队自检通过" : "排队自检失败")
        exit(ok ? 0 : 1)
    }
}
