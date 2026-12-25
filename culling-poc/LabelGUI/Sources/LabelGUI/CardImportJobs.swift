import AppKit
import SwiftUI

// MARK: - 导一张卡 = 照片一段（占顶栏那一个进度条）+ 视频一段（在后台）
//
// 以前一张卡一口气导完才打开：照片虽然先导，可要等几十上百 GB 的视频也导完才能看、才开始分析（SD 卡上 128 GB 视频约 10 分钟）。
// 现在照片导完就放开界面（打开、分析），视频交给 VideoImportLane 接着导，批量页上另有一条自己的进度和「停下」。
// 两段各自重做自己那一半计划（CardImporter.Part）、各自一次 execute，数据安全那几条不变。
// 几张卡排着队时先把每张卡的照片都导完，再轮到视频。两段都完、一点问题都没有，才说「可以格式化了」、才自动推出卡。

/// 只在主线程上读写：收尾之后才到的进度一律不算（进度是 Task 排进主线程的，可能比收尾那一下晚到）。
private final class ImportLiveBox: @unchecked Sendable {
    var on = true
}

extension CardImporter {
    /// 开始导的那一刻，按卡和目标文件夹现在的样子重新做一遍计划（只做 part 那一半）—— 确认框可能开了很久，同一个文件夹也
    /// 可能刚导过另一张卡（审查发现：拿旧计划逐个文件处理冲突，会把两台相机同号的 RAW 和 JPG 拼成一张）。
    static func replan(_ plan: Plan, part: Part, ledgerURL: URL, cancel: AnalysisEngine.CancelFlag) throws -> Plan {
        var fresh = try CardImporter.plan(source: plan.source, destination: plan.destination, mustExist: plan.mustExist,
                                          backup: plan.backup.map {
                                              Target(destination: $0.destination, mustExist: $0.mustExist,
                                                     appending: false, issue: nil)
                                          },
                                          ledger: Ledger.load(from: ledgerURL), includeImported: plan.includeImported,
                                          includeVideos: plan.videos.included, part: part, cancel: cancel)
        // 卷身份按确认那一刻的比（排队时盘被拔、原路径上留下空文件夹的话，现在重算出来的就是系统盘）。
        fresh.mustExistVolume = plan.mustExistVolume
        fresh.backup?.mustExistVolume = plan.backup?.mustExistVolume
        return fresh
    }

    /// 「导入中 12/80 个文件 · 1.2 GB/8 GB · 210 MB/s · 还要约 32 秒」
    static func progressLine(_ head: String, files: Int, of fileCount: Int, bytes: Int64, of total: Int64,
                             elapsed: TimeInterval) -> String {
        var text = "\(head) \(files)/\(fileCount) 个文件 · \(BatchStore.sizeText(bytes))/\(BatchStore.sizeText(total))"
        if elapsed > 3, bytes > 0 {
            let speed = Double(bytes) / elapsed
            text += " · \(BatchStore.sizeText(Int64(speed)))/秒"
            if elapsed > 5 { text += " · 还要约 \(Outcome.durationText(max(1, Double(total - bytes) / speed)))" }
        }
        return text
    }

    /// 一张卡两段都导完、没出问题：横幅上说一句。
    struct CardDone: Identifiable, Equatable {
        enum Eject: Equatable { case none, working, done, failed(String) }

        let id = UUID()
        let card: String
        let source: URL
        /// 「存储卡「X」：312 张、8 个视频导进来了，都从盘上重读核对过。可以格式化了」
        let text: String
        /// 卡上的照片和视频全在电脑上了、都核对过。
        let safe: Bool
        var eject = Eject.none
    }

    /// 一张卡的结果。最后那一段有问题（有文件没导进来、备份没写全、读不出来……）返回 nil：那些由 Outcome.notice 说「先别
    /// 格式化」。照片那段有问题、视频那段好好的：还是说一句视频导完了，但不算可以格式化。
    /// `plans` / `outcomes`：照片那段、视频那段（没有的那段不给），按先后。
    static func cardDone(card: String, plans: [Plan], outcomes: [Outcome]) -> CardDone? {
        guard let first = plans.first, let last = plans.last, plans.count == outcomes.count else { return nil }
        func clean(_ o: Outcome) -> Bool {
            !o.cancelled && o.aborted == nil && o.missingFiles == 0 && o.scanProblems.isEmpty && !o.backupIncomplete
                && o.videosOutside == 0
        }
        guard let final = outcomes.last, clean(final) else { return nil }
        let photosClean = outcomes.dropLast().allSatisfy(clean)
        let outcomes = photosClean ? outcomes : [final]
        let shots = outcomes.reduce(0) { $0 + $1.copiedShots }, clips = outcomes.reduce(0) { $0 + $1.copiedVideos }
        let backedUp = outcomes.reduce(0) { $0 + $1.backupCopiedFiles }
        guard shots + clips + backedUp > 0 else { return nil }
        var parts: [String] = []
        if shots > 0 { parts.append("\(shots) 张") }
        if clips > 0 { parts.append("\(clips) 个视频") }
        var text = "存储卡「\(card)」："
        if parts.isEmpty {
            text += "补了 \(backedUp) 个文件的备份"
        } else if shots == 0 {
            // 只有视频：不会打开哪个文件夹，说清楚在哪。
            let folder = last.destination.appendingPathComponent(videoSubfolder, isDirectory: true)
            text += "\(clips) 个视频导到了 \(displayPath(folder))"
        } else {
            text += parts.joined(separator: "、") + "导进来了"
        }
        if !parts.isEmpty, backedUp > 0 { text += "，另备份了 \(backedUp) 个文件" }
        text += "，都从盘上重读核对过"
        // 没有问题、可也不能说「可以格式化」的几种：照实列出来。
        var left: [String] = photosClean ? [] : ["照片那边有没导全的，看另一条提醒"]
        let videosOff = outcomes.map(\.videosLeftOut).max() ?? 0
        if videosOff > 0 { left.append("\(videosOff) 个视频没导（「视频也导入」关着）") }
        if let other = plans.compactMap(\.otherFilesText).first { left.append(other) }
        // 卡上的东西第一段就全扫过一遍（只有视频的卡：那一段也扫）。
        if let empty = first.emptyFilesText { left.append(empty) }
        if let stray = first.strayPhotosText { left.append(stray) }
        // 照片按第一段、视频按最后一段数（和下面「不在原来位置」一样）。
        let owedShots = first.backupOwed, owedClips = last.videos.backupOwed
        if owedShots + owedClips > 0 {
            left.append("\(Plan.countsText(owedShots, owedClips))上次备份没写成、备份里到现在还没有（要补：开着第二份备份再插这张卡、勾「以前导入过的也再导一遍」，导进原来那个文件夹）")
        }
        // 照片按第一段开始时看到的算（两段之间用户可能已经在挑片、挪废片了），视频按最后一段的。
        let goneShots = first.importedGone, goneClips = last.videos.importedGone
        if goneShots + goneClips > 0 {
            let what = [goneShots > 0 ? "\(goneShots) 张照片" : nil, goneClips > 0 ? "\(goneClips) 个视频" : nil]
            left.append("\(what.compactMap { $0 }.joined(separator: "、"))以前导过、已经不在原来的位置了（挪走、改名、删了，或那块盘没插上），这次没重导")
        }
        text += left.isEmpty ? "。可以格式化了" : "。格式化之前看一眼：" + left.joined(separator: "；")
        return CardDone(card: card, source: first.source, text: text, safe: left.isEmpty)
    }
}

// MARK: - 照片这一段

extension BatchStore {
    /// 导入一张卡。确认框里的计划只当「导哪张卡、导到哪、要不要重导」，开始时重做（CardImporter.replan）。
    /// 照片导完不直接切场次：记在 `finishedImport`，BatchView 闲着就打开（正在挑片 / 审片就留横幅）。视频交给 videoLane。
    func importFromCard(_ plan: CardImporter.Plan, analyzeAfter: Bool, ejectAfter: Bool = false) {
        // 只有视频要导：不占顶栏，正在分析也不用停。
        if !plan.hasPhotoWork, plan.hasVideoWork {
            videoLane.add(VideoImportLane.Job(plan: plan, eject: ejectAfter))
            importCompletions += 1      // 前面排队导完的那批还等着打开
            return
        }
        guard !isRunning else {
            lastError = "正在处理中，先点“取消”再导入"
            return
        }
        isRunning = true
        importing = true
        importingSource = plan.source
        lastError = nil
        progressFraction = nil
        progressText = "核对存储卡「\(plan.sourceName)」…"
        let flag = freshCancelFlag()
        let ledgerURL = dataDir.appendingPathComponent(CardImporter.ledgerFileName)
        let card = plan.sourceName
        let live = ImportLiveBox()
        // 导卡期间不让 Mac 闲置睡眠（优化分析 NR1）：一张婚礼卡连第二份备份要导十几分钟，人一走开就停在半路。
        // 一张卡一个：排着队的下一张卡导的时候是 CardImportCenter 再调一次这里，自己拿自己的。
        let sleepGuard = longTasks.begin(.cardImport)

        Task.detached { [weak self] in
            defer { sleepGuard.end() }  // 所有出口（读卡失败、取消、导完、出错）都放掉
            let fresh: CardImporter.Plan
            do {
                fresh = try CardImporter.replan(plan, part: .photos, ledgerURL: ledgerURL, cancel: flag)
            } catch {
                await MainActor.run { [weak self] in
                    live.on = false
                    guard let self else { return }
                    self.isRunning = false
                    self.importing = false
                    self.importingSource = nil
                    if flag.isSet {
                        self.progressText = "已取消导入，存储卡上的照片没动"
                    } else {
                        self.progressText = ""
                        self.addImportNotice("存储卡「\(card)」读不了（\(CardImporter.describe(error))），没导 —— 先别格式化存储卡")
                    }
                    // 这张没导成，前面排队导完的那批还等着打开、分析（审查发现：以前会就此没人管）。
                    self.importCompletions += 1
                    self.videoLane.pump()
                }
                return
            }
            // 有备份时字节连备份一起算（进度条走到头 = 两份都写完）。
            let total = max(fresh.totalBytes + (fresh.backup?.totalBytes ?? 0), 1)
            let fileCount = fresh.fileCount
            let started = Date()
            var outcome = CardImporter.execute(fresh, ledgerURL: ledgerURL, cancel: flag) { files, bytes in
                Task { @MainActor [weak self] in
                    guard let self, live.on else { return }
                    self.progressText = CardImporter.progressLine("导入中", files: files, of: fileCount, bytes: bytes, of: total,
                                                                  elapsed: Date().timeIntervalSince(started))
                    self.progressFraction = Double(bytes) / Double(total)
                }
            }
            let videosNext = !outcome.cancelled && outcome.aborted == nil && fresh.hasVideoWork
            if videosNext {
                // 导不了的视频由后台那一段导完再说，别两边各说一遍。
                outcome.videosOutside = 0
            } else if outcome.aborted != nil, fresh.hasVideoWork {
                // 整个停下来了（卡拔了、盘满了）：视频也没轮到，算在「没导进来」里。
                outcome.plannedFiles += fresh.videos.newCount
            }
            let result = outcome
            await MainActor.run { [weak self] in
                live.on = false
                guard let self else { return }
                self.isRunning = false
                self.importing = false
                self.importingSource = nil
                self.progressFraction = nil
                self.progressText = videosNext && fresh.fileCount == 0 ? "没有新照片" : result.summary
                if videosNext {
                    self.progressText += " · \(fresh.videos.newCount) 个视频接着在后台导"
                } else if result.cancelled, fresh.hasVideoWork {
                    self.progressText += " · \(fresh.videos.newCount) 个视频也没导"
                }
                if let notice = result.notice(card: card) { self.addImportNotice(notice) }
                // 有照片才打开、分析。照片都走完了、停在别的上（备份之类）的也打开。
                let hasPhotos = result.copiedShots > 0 || !fresh.alreadyThere.isEmpty
                if !result.cancelled, result.aborted == nil || result.photosDone, hasPhotos {
                    self.recordFinishedImport(CardImporter.FinishedImport(folder: fresh.destination, analyze: analyzeAfter,
                                                                          shots: result.copiedShots))
                }
                if videosNext {
                    self.videoLane.add(VideoImportLane.Job(plan: plan, photos: (fresh, result), eject: ejectAfter))
                } else {
                    self.finishCard(card, plans: [fresh], outcomes: [result], eject: ejectAfter)
                }
                self.importCompletions += 1
                self.videoLane.pump()
            }
        }
    }

    /// 一张卡两段都完了：没出问题就留一条横幅；勾了「推出存储卡」、而且真的都在电脑上了，推出它。
    func finishCard(_ card: String, plans: [CardImporter.Plan], outcomes: [CardImporter.Outcome], eject: Bool) {
        guard let done = CardImporter.cardDone(card: card, plans: plans, outcomes: outcomes) else { return }
        // 同一张卡又导了一次：换成新的这条（已经推出的那条是另一次插卡，留着）。
        cardsDone.removeAll { $0.source.path == done.source.path && $0.eject != .done }
        cardsDone.append(done)
        if cardsDone.count > 3 { cardsDone.removeFirst() }
        if eject, done.safe { ejectCard(done.id) }
    }

    /// 横幅上的「推出存储卡」，和勾了「导完推出」自动走的那一次。
    func ejectCard(_ id: UUID) {
        guard let i = cardsDone.firstIndex(where: { $0.id == id }), cardsDone[i].eject != .working, cardsDone[i].eject != .done
        else { return }
        let source = cardsDone[i].source
        // 这张卡又在导了（横幅还留着的时候再导了一次）：别从底下抽走。
        if importingSource?.path == source.path || videoLane.holds(source) {
            cardsDone[i].eject = .failed("这张卡还在导，导完再推出")
            return
        }
        // 正开着卡上的文件夹看（没导就直接打开的那种）：先别从底下抽走。
        if let open = photoDir, open.standardizedFileURL.path.hasPrefix(source.standardizedFileURL.path + "/") {
            cardsDone[i].eject = .failed("现在打开的就是这张卡上的文件夹，换一个文件夹再推出")
            return
        }
        cardsDone[i].eject = .working
        let ejector = cardEjector
        Task.detached { [weak self] in
            let problem = ejector(source)
            await MainActor.run { [weak self] in
                guard let self, let i = self.cardsDone.firstIndex(where: { $0.id == id }) else { return }
                // 推出成功的那一刻卸载通知可能先到（cardUnmounted 已经改成 .done）。
                if self.cardsDone[i].eject == .working { self.cardsDone[i].eject = problem.map { .failed($0) } ?? .done }
            }
        }
    }

    /// 卡已经不在了（推出、拔掉）：横幅上不再给「推出」；还没导完的视频停下、说一声。
    func cardUnmounted(_ root: URL) {
        videoLane.cardGone(root)
        for i in cardsDone.indices where cardsDone[i].source.path == root.path { cardsDone[i].eject = .done }
    }
}

/// 推出存储卡。返回 nil = 推出去了，否则是给人看的原因。会等系统把盘卸下来，别在主线程上调。
enum CardEjector {
    @Sendable static func eject(_ root: URL) -> String? {
        // 无头（回归、自检、快照）一律不碰真的盘。
        guard !AppRuntime.headless else { return "无头模式不推出" }
        guard (try? root.resourceValues(forKeys: [.isVolumeKey]))?.isVolume == true else { return "它不是一整块盘" }
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: root)
            return nil
        } catch {
            return "可能有别的程序正在用它（\((error as NSError).localizedDescription)）"
        }
    }
}

// MARK: - 视频这一段：后台一条线，一次一张卡

@MainActor
final class VideoImportLane: ObservableObject, QuitExportTarget {
    struct Job {
        /// 确认框里那份计划（开始时重做视频那一半）。
        let plan: CardImporter.Plan
        /// 照片那一段的计划和结果（没有照片要导的 = nil）。
        var photos: (CardImporter.Plan, CardImporter.Outcome)?
        var eject = false
    }

    struct Progress: Equatable {
        let card: String
        let source: URL
        var text: String
        var fraction: Double?
        var stopping = false
    }

    @Published private(set) var current: Progress?
    @Published private(set) var waiting: [Job] = []
    private var flag = AnalysisEngine.CancelFlag()
    /// 正在导的那张卡已经被拔了（马上就停）：同一个挂载点再插上的是另一次插卡，照样要问。
    private var currentGone = false
    private weak var store: BatchStore?

    init(store: BatchStore) { self.store = store }

    /// 这张卡的视频在导 / 排着：别再为它弹确认框。
    func holds(_ root: URL) -> Bool {
        (current?.source.path == root.path && !currentGone) || waiting.contains { $0.plan.source.path == root.path }
    }

    func add(_ job: Job) {
        waiting.append(job)
        pump()
    }

    /// 照片优先：还有卡的照片在导、排着队，就先等着（importFromCard 收尾、排队的变了都会再来问一次）。
    func pump() {
        guard current == nil, let store, !store.importing, store.queuedCardImports == 0, !waiting.isEmpty else { return }
        start(waiting.removeFirst())
    }

    /// 横幅上的「停下」：只停正在导的这张卡。
    func stopCurrent() {
        guard current != nil else { return }
        flag.set()
        current?.stopping = true
        current?.text = "正在停下…"
    }

    /// 卡被拔了：正在导的停下（不然很快插上另一张同名的卡，会接着从那张上读），排着的不导了 —— 都说一声。
    func cardGone(_ root: URL) {
        if current?.source.path == root.path, !currentGone {
            currentGone = true
            stopCurrent()
        }
        for job in waiting where job.plan.source.path == root.path { sayNotImported(job, "被拔掉了") }
        waiting.removeAll { $0.plan.source.path == root.path }
    }

    private func sayNotImported(_ job: Job, _ why: String) {
        store?.addImportNotice("存储卡「\(job.plan.sourceName)」的 \(job.plan.videos.newCount) 个视频没导（\(why)）—— " +
                               "先别格式化存储卡，再插一次会接着导")
    }

    private func start(_ job: Job) {
        guard let store else { return }
        currentGone = false
        let card = job.plan.sourceName
        let flag = AnalysisEngine.CancelFlag()
        self.flag = flag
        current = Progress(card: card, source: job.plan.source, text: "核对卡上的视频…")
        store.videoPercent = 0
        let ledgerURL = store.dataDir.appendingPathComponent(CardImporter.ledgerFileName)
        let sleepGuard = store.longTasks.begin(.videoImport)
        let live = ImportLiveBox()
        Task.detached { [weak self] in
            defer { sleepGuard.end() }
            let fresh: CardImporter.Plan
            do {
                fresh = try CardImporter.replan(job.plan, part: job.photos == nil ? .videosAlone : .videos,
                                                ledgerURL: ledgerURL, cancel: flag)
            } catch {
                await MainActor.run { [weak self] in
                    live.on = false
                    guard let self else { return }
                    self.sayNotImported(job, self.currentGone ? "被拔掉了" : flag.isSet ? "停下了"
                        : "读不了卡：\(CardImporter.describe(error))")
                    self.finish()
                }
                return
            }
            let total = max(fresh.totalBytes + (fresh.backup?.totalBytes ?? 0), 1)
            let fileCount = fresh.fileCount
            let started = Date()
            var outcome = CardImporter.execute(fresh, ledgerURL: ledgerURL, cancel: flag, progressInterval: 0.25) { files, bytes in
                Task { @MainActor [weak self] in
                    guard let self, live.on, self.current?.stopping == false else { return }
                    self.current?.text = CardImporter.progressLine("", files: files, of: fileCount, bytes: bytes, of: total,
                                                                   elapsed: Date().timeIntervalSince(started))
                        .trimmingCharacters(in: .whitespaces)
                    let fraction = Double(bytes) / Double(total)
                    self.current?.fraction = fraction
                    // 页签上那句按 5% 一档：整个批量页跟着它重画，不能每 0.25 秒一次。
                    let percent = Int(fraction * 100) / 5 * 5
                    if self.store?.videoPercent != percent { self.store?.videoPercent = percent }
                }
            }
            // 照片那一段已经说过的读不出来的地方，别再说一遍。
            if let said = job.photos?.1.scanProblems, said == outcome.scanProblems { outcome.scanProblems = [] }
            let result = outcome
            await MainActor.run { [weak self] in
                live.on = false
                guard let self, let store = self.store else { return }
                if result.cancelled {
                    let left = max(0, fileCount - result.copiedFiles)
                    store.addImportNotice("存储卡「\(card)」：视频导了 \(result.copiedVideos) 个就\(self.currentGone ? "被拔掉了" : "停下了")，还有 \(left) 个没导 —— " +
                                          "先别格式化存储卡，再插一次会接着导")
                }
                if let notice = result.notice(card: card) { store.addImportNotice(notice) }
                // 先放下这张卡，再说导完、推出它：还算「在导」的卡推不出去（ejectCard 会拦）。
                self.finish()
                store.finishCard(card, plans: (job.photos.map { [$0.0] } ?? []) + [fresh],
                                 outcomes: (job.photos.map { [$0.1] } ?? []) + [result], eject: job.eject)
            }
        }
    }

    private func finish() {
        current = nil
        currentGone = false
        store?.videoPercent = nil
        pump()
    }

    /// 离屏快照（--batch-ui --card-banners）：假装正导到一半。
    func showForSnapshot(_ progress: Progress) { if AppRuntime.headless { current = progress } }

    // MARK: ⌘Q（和水印页、拼图页的导出同一套）

    var quitExportPage: QuitGuard.ExportPage { .cardVideos }
    var isExporting: Bool { current != nil || !waiting.isEmpty }

    func cancelExport() {
        for job in waiting {
            sayNotImported(job, "还没轮到就停下了")
        }
        waiting = []
        if current?.stopping == false { stopCurrent() }
    }
}

// MARK: - 批量页上的两种横幅

struct CardVideoBanner: View {
    @ObservedObject var lane: VideoImportLane

    var body: some View {
        if let now = lane.current {
            HStack(spacing: 10) {
                Image(systemName: "video.fill").foregroundStyle(AppPalette.accent)
                Text("后台导视频「\(now.card)」：\(now.text)" + (lane.waiting.isEmpty ? "" : " · 后面还有 \(lane.waiting.count) 张卡"))
                    .font(.callout.monospacedDigit())
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                if let fraction = now.fraction {
                    ProgressView(value: min(1, max(0, fraction))).frame(width: 120).controlSize(.small)
                }
                Button("停下") { lane.stopCurrent() }
                    .controlSize(.small)
                    .disabled(now.stopping)
                    .help("已经导完的视频留着，正在拷的那一个不留半截；再插一次会接着导")
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(AppPalette.accent.opacity(0.10))
        }
    }
}

struct CardDoneBanner: View {
    @ObservedObject var store: BatchStore

    var body: some View {
        ForEach(store.cardsDone) { done in
            HStack(spacing: 10) {
                Image(systemName: done.safe ? "checkmark.seal.fill" : "checkmark.circle").foregroundStyle(AppPalette.pick)
                Text(done.text + ejectText(done.eject)).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer()
                if done.eject != .done {
                    Button(done.eject == .working ? "正在推出…" : "推出存储卡") { store.ejectCard(done.id) }
                        .controlSize(.small)
                        .disabled(done.eject == .working)
                }
                Button { store.cardsDone.removeAll { $0.id == done.id } } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(AppPalette.secondary)
                    .help("知道了")
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(AppPalette.pick.opacity(0.12))
        }
    }

    private func ejectText(_ state: CardImporter.CardDone.Eject) -> String {
        switch state {
        case .none, .working: return ""
        case .done: return "。卡已经推出，可以拔了"
        case .failed(let why): return "。没推出来：\(why)"
        }
    }
}
