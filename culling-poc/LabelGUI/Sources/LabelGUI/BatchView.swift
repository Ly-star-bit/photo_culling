import SwiftUI
import AppKit
import Combine
import CoreImage
import UniformTypeIdentifiers

struct BatchView: View {
    @ObservedObject var store: BatchStore
    @State private var inspectedID: String?
    /// ⌘-click multi-selection for batch verdict changes.
    @State private var selectedIDs: Set<String> = []
    /// Keyboard focus in the grid: ←/→ move it, space opens the inspector,
    /// 1/2/3/0 apply verdicts without opening anything.
    @State private var focusedID: String?
    // View preferences persist across launches (they reset to defaults every
    // start before, so the thumbnail size and export settings were re-done
    // every session).
    @AppStorage("batch.thumbSize", store: AppRuntime.viewDefaults) private var thumbSize: Double = 140
    @State private var showTrashConfirm = false
    @State private var showClearRecentsConfirm = false
    /// JPG 交付导出设置。质量（60–100）是旧版存的：新的导出设置还没存过时拿它起默认。
    @AppStorage("batch.jpegQuality", store: AppRuntime.viewDefaults) private var jpegQuality: Double = 90
    @AppStorage("batch.jpegIncludeUsable", store: AppRuntime.viewDefaults) private var jpegIncludeUsable = true
    @AppStorage("batch.jpegOverwrite", store: AppRuntime.viewDefaults) private var jpegOverwrite = false
    @State private var showJPEGSheet = false
    /// 导出 JPG 面板上的「范围」（UX-03）：每次打开面板时定（选了照片 = 选中的，否则上次的精选 / 精选 + 可用）。
    @State private var jpegScope: JPEGExportScope = .picksUsable
    /// 导出 JPG 的具名预设、勾着一起导的几套（GP-09，存数据目录的 delivery/jpeg_presets.json）。
    @StateObject private var jpegPresets = JPEGPresetStore(dataDir: appDataDir)
    /// 高ISO RAW 导出 (降噪流程)。
    @State private var showISOSheet = false
    /// 精华 Top N（Aftershoot 的 Sneak Peek）：当天发朋友圈用的那二十张。
    @State private var showHighlightsSheet = false
    /// 「导入客户选择…」对话框。
    @State private var showClientImport = false
    @AppStorage("batch.highlightsCount", store: AppRuntime.viewDefaults) private var highlightsCount = 20
    /// 旧版存的精华长边 / JPG 导出长边 (0 = 原尺寸)：新的导出设置还没存过时拿它们起默认，老用户的选择不丢。
    @AppStorage("batch.highlightsMaxPixel", store: AppRuntime.viewDefaults) private var highlightsMaxPixel = 2048
    @AppStorage("batch.isoThreshold", store: AppRuntime.viewDefaults) private var isoThreshold = 3200
    @AppStorage("batch.isoKeepersOnly", store: AppRuntime.viewDefaults) private var isoKeepersOnly = true
    @AppStorage("batch.jpegMaxPixel", store: AppRuntime.viewDefaults) private var jpegMaxPixel = 0
    /// 导出 JPG / 精华 Top N 各自的交付设置（DeliveryOptions 的 JSON；空 = 还没改过，用默认）。
    @AppStorage("batch.jpegDelivery", store: AppRuntime.viewDefaults) private var jpegDeliveryRaw = ""
    @AppStorage("batch.highlightsDelivery", store: AppRuntime.viewDefaults) private var highlightsDeliveryRaw = ""
    /// 「导出选片确认表」菜单里的「带水印（用水印页的签名）」：记住，默认关。
    @AppStorage("batch.proofWatermark", store: AppRuntime.viewDefaults) private var proofWatermarkOn = false
    /// 水印页的只读快照（ContentView 给：它同时拿着水印页）；nil = 没有水印页（离屏快照），菜单里不出这一项。
    private let proofWatermark: (@MainActor () -> ProofWatermark?)?
    /// 连拍挑选（全窗口，占审片模式的位置）。nil = 在网格。
    @State private var pickRequest: PickRequest?
    /// 网格实际宽度 — ↑/↓ 换行导航需要估算列数。
    @State private var gridWidth: CGFloat = 800
    /// 顶栏现在多宽、「全写」「去字」两档各要多宽（量出来的，barTier 按它们挑档）。
    @State private var barWidth: CGFloat = 0
    @State private var fullBarWidth: CGFloat = 0
    @State private var iconsBarWidth: CGFloat = 0
    /// 顶栏上「排序」那个菜单实际多宽（量宽度的替身按它占位）。
    @State private var sortPickerWidth: CGFloat = 84
    /// 大场次的宽高比在后台读完了（aspects）：加一，网格按真的比例再排一次。
    @State private var aspectEpoch = 0
    /// 网格的可见顺序、分区、分行结果，按「store 变过几回 + 视图选项」记住（GridMemo）：按一下方向键什么都不用重算。
    @State private var memo = GridMemo()
    /// 格子右键菜单读的选中和版本（GridMenuState）：body 每次抄一份选中，张数一变加一。@State 存引用、批量页不订阅。
    @State private var menuState = GridMenuState()
    /// 网格里现在看得见哪些章节（时间轴画「你在这」）。故意用 @State 存引用而不是
    /// @StateObject：批量页不订阅它，滚动时只有时间轴重画。
    @State private var viewport: GridViewport

    /// viewport 只给离屏测试用（--batch-ui --scroll-test 从外面读它，验证滚出去的格子会不会注销）。
    init(store: BatchStore, viewport: GridViewport? = nil, proofWatermark: (@MainActor () -> ProofWatermark?)? = nil) {
        self.store = store
        _viewport = State(initialValue: viewport ?? GridViewport())
        self.proofWatermark = proofWatermark
    }

    enum GridMode: String, CaseIterable {
        case byVerdict = "按判决"
        case byGroup = "按分组"
    }
    /// 按分组 = 每个多张场一行（Aftershoot 的重复组视图）；一组一组细挑按 C 进连拍挑选。
    @AppStorage("batch.gridMode", store: AppRuntime.viewDefaults) private var gridMode: GridMode = .byVerdict
    /// 分组模式下单张照片（没有连拍、不用挑）收在最后的折叠区里，默认收起 ——
    /// 以前每张单张也占一整行，真正要挑的连拍被冲散，得一直往下滚着找。
    @AppStorage("batch.showSingles", store: AppRuntime.viewDefaults) private var showSingles = false
    /// 右侧筛选面板（判废线 / 分组 / 视图与提醒）。调完阈值基本不再碰，小屏上收起来给网格让地方（⌥⌘S）。
    @AppStorage("batch.showControls", store: AppRuntime.viewDefaults) private var showControls = true
    /// 已定的场默认叠起来（Aftershoot 的叠放）：只显示留下的，被废的收成一个按钮。这里记的是
    /// 手动展开了的场。换场次清空。
    @State private var expandedTakes: Set<Int> = []
    /// 只看待处理的场 —— 3000 张的婚礼里绝大多数场只有 1 张，真正要取舍的堆栈
    /// 本来全被它们淹掉。「待处理」= 还留着 2 张以上没淘汰的场；已经定成
    /// 1 张精选、其余废片的，活儿干完了就自动从视野里消失。
    @AppStorage("batch.pendingTakesOnly", store: AppRuntime.viewDefaults) private var pendingTakesOnly = false
    /// 场内按评分排（Aftershoot 的重复组里 AI 选中的排第一）。默认按拍摄顺序，
    /// 因为连拍的时间线本身就是信息（哪张是最后按的）。
    @AppStorage("batch.takeSortByScore", store: AppRuntime.viewDefaults) private var takeSortByScore = false
    /// D 键上一次落在哪一场 —— 焦点丢了（比如废纸篓清掉了那张）时的回退。
    @State private var lastVisitedTake: Int?
    @State private var showAcceptAllConfirm = false
    /// 这次「接受推荐」的范围：nil = 全部章节，否则只这一章（确认框的字跟着它）。
    @State private var acceptScope: Int?
    @State private var acceptPreview: (takes: Int, rejects: Int) = (0, 0)
    @State private var showStatsPopover = false
    /// 状态栏「N 台机身」点开的对时面板。
    @State private var showBodyClock = false
    /// 快捷键一览（状态栏右下角的键盘图标，或网格里按 ?）。
    @State private var showShortcuts = false
    /// 从访达拖文件夹进来时的高亮。
    @State private var folderDropTargeted = false
    /// 「选择文件夹…」的面板 / 提示框开着（runModal 期间）：存储卡导完别在这时候切场次。
    @State private var modalPanelOpen = false
    /// 审片里按 C 去挑连拍的：挑完回到审片（同一个顺序、停在挑完那张），不是回网格。
    @State private var reviewAfterPick = false
    /// Fullscreen review: one big photo + filmstrip, digit-verdicts auto-advance.
    @State private var reviewMode = false
    /// The grid order FROZEN when the inspector / review mode opened. Paging
    /// used to follow the live `visibleItems`: re-judging a photo moved it to
    /// another section (or out of the filtered list), so → jumped into the
    /// reject section or the arrows died. Trash intersects this with the live
    /// ids; a session switch clears it.
    @State private var pagingOrder: [String] = []
    /// 这一轮审片里「跳过废片」能不能起作用：进来的那一刻定死。算成活的话，先筛选废片再审、救回一张，
    /// 「有留下的了」立刻成立，整轮只剩那一张（审查发现）；反过来废掉最后一张留下的又会突然不跳。
    @State private var reviewSkippable = true

    var body: some View {
        let _ = BatchPerf.body("批量页")
        let _ = memo.attach(store)
        let _ = menuState.sync(selectedIDs) { id, selected in AnyView(cellMenuItems(id, selected: selected)) }
        Group {
            if reviewMode {
                ReviewView(store: store, orderIDs: pagingOrder, rejectsSkippable: reviewSkippable,
                           focusedID: $focusedID, reviewMode: $reviewMode) { id in
                    // 审到一组连拍：C 直接去挑这一场，挑完回到审片接着往下。
                    // 只挑这一场（.only）：⏎ 定完自动回来，不会顺着去挑别的组。
                    guard let item = store.item(withID: id), (store.takeSizes[item.take] ?? 0) >= 2 else { return }
                    reviewAfterPick = true
                    reviewMode = false
                    pickRequest = .only(item.take, focus: id)
                }
            } else if let request = pickRequest {
                PickView(store: store, request: request, sortByScore: takeSortByScore) { focusID in
                    pickRequest = nil
                    // 从审片过来的：回审片（顺序还是进审片时冻结的那份），停在按 C 的那张 —— focusedID
                    // 一直没动；那张被废了而跳过废片开着，ReviewView.onAppear 会落到它后面第一张留下的。
                    // 以前这里把焦点换成挑选里高亮的那张（可能在别的场），中间的照片就悄悄跳过了。
                    if reviewAfterPick {
                        reviewAfterPick = false
                        reviewMode = true
                        return
                    }
                    if let focusID {
                        focusedID = focusID
                        lastVisitedTake = store.item(withID: focusID)?.take
                    }
                }
                .id(request)
            } else {
                VStack(spacing: 0) {
                    topBar
                    ThemedDivider()
                    // 分组模式的工具自己一行。顶栏 27 个控件在 1280pt 必然溢出 ——
                    // 长文件夹名把「撤销/审片」挤出窗口的工单已经出过一次。
                    if gridMode == .byGroup && !store.items.isEmpty {
                        groupToolbar
                        ThemedDivider()
                    }
                    if !selectedIDs.isEmpty {
                        bulkActionBar
                        ThemedDivider()
                    }
                    // Plain HStack: the old HSplitView had a fixed-width right
                    // pane, so its divider never moved anyway.
                    HStack(spacing: 0) {
                        gridArea
                            .frame(minWidth: 500, maxWidth: .infinity)
                        // 第一次打开（还没有分析结果）右栏先不出来：四根滑杆和空直方图没有东西可调（U7）。
                        if showControls, !store.items.isEmpty {
                            ThemedDivider(vertical: true)
                            BatchControlPanel(store: store)
                                .frame(width: 300)
                                .transition(.move(edge: .trailing))
                        }
                    }
                    importBanner
                    ThemedDivider()
                    statusBar
                }
                // 从访达把文件夹拖进来就打开（Aftershoot / Narrative 都这样）；拖的是照片就打开它所在的文件夹。
                .overlay {
                    if folderDropTargeted {
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(AppPalette.accent, lineWidth: 3)
                            .background(AppPalette.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                            .overlay(
                                Label("松开打开这个文件夹", systemImage: "folder.badge.plus")
                                    .font(.title3.bold())
                                    .foregroundStyle(OnPhotoPalette.text)
                                    .padding(.horizontal, 18).padding(.vertical, 10)
                                    .background(.black.opacity(0.7), in: Capsule())
                            )
                            .padding(6)
                            .allowsHitTesting(false)
                    }
                }
                .onDrop(of: [.fileURL], isTargeted: $folderDropTargeted) { providers in
                    guard let provider = providers.first else { return false }
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        guard let url else { return }
                        DispatchQueue.main.async { openDroppedFolder(url) }
                    }
                    return true
                }
            }
        }
        // 判决没存上 / 场次文件读坏了的常驻提醒（PersistBanner.swift）：审片、连拍挑选时也在。
        .safeAreaInset(edge: .top, spacing: 0) { persistBanner }
        .sheet(isPresented: Binding(
            get: { inspectedID != nil },
            set: { if !$0 { inspectedID = nil } }
        )) {
            if let id = inspectedID {
                PhotoInspector(store: store, inspectedID: $inspectedID,
                               gridOrder: pagingOrder, initialID: id) { currentID in
                    inspectedID = nil
                    if let item = store.item(withID: currentID) {
                        pickTake(item.take, focus: currentID)
                    }
                }
                .themedSheet()
            }
        }
        // 换了一场拍摄就把选择/焦点全部丢掉。留着的话批量改判栏还显示"已选 3 张"，
        // 点下去会把判决写进新场次里根本不存在的 id（同名文件则改判错照片）。
        // 存储卡导完：闲着（网格就在眼前）就直接打开、开始分析；正在挑片 / 审片 / 看大图 / 开着导出框，
        // 就只留一条横幅 —— 自动切场次会把没确认的挑选草稿、审片位置一起扔掉（审查发现）。
        .onChange(of: store.importCompletions) { openFinishedImportIfIdle() }
        .onAppear { openFinishedImportIfIdle() }
        .onChange(of: store.photoDir) {
            reviewMode = false
            reviewAfterPick = false
            selectedIDs = []
            focusedID = nil
            inspectedID = nil
            pagingOrder = []
            pickRequest = nil
            expandedTakes = []
            // 新的这一场的宽高比后台先读（PI-05，见网格的 onAppear）。不另挂 onChange：批量页每重算一次（方向键一下一次）
            // 每个修饰都要比一遍。
            warmAspects()
        }
        // 实时桥（§9.6b）：这几样开着时 AI 的改判 / 切场次 / 定位照片要等或者不做。只往 store 上记，界面不变
        .onChange(of: liveFlags, initial: true) { store.liveUI = liveFlags }
        // 菜单栏「文件」里的打开文件夹 ⌘O、开始 / 重新分析 ⌘R、导出 JPG… ⇧⌘E（UX-08，FileMenuCommands.swift）：
        // 能不能点在这里算好、变了才同步过去；点了发通知回来。挂在一个按值比的小视图上（BatchMenuBridge）。
        .background { BatchMenuBridge(flags: menuFlags, run: runMenuCommand).equatable() }
        // 重新分析原地覆盖了预览图时，缩略图缓存在 BatchStore.runAnalysis 收尾就作废了（只作废重写了预览的那几张）：
        // 以前在这里收通知再清，用户不在批量页时这个视图不在树里、收不到，回来是旧图。
        // 废片进废纸篓后这些 id 就没了，留着同样会写到不存在的照片上。
        .onChange(of: store.items.count) {
            let live = Set(store.items.map(\.id))
            selectedIDs.formIntersection(live)
            pagingOrder.removeAll { !live.contains($0) }
            if let focused = focusedID, !live.contains(focused) { focusedID = nil }
            if let inspected = inspectedID, !live.contains(inspected) { inspectedID = nil }
        }
        // 筛选、分组方式、单张区、场的展开收起、换章（含 [ ] 和时间轴）一变，看不见的选中就剪掉。
        .onChange(of: selectionScope) { pruneSelectionToVisible() }
        // 格子的右键菜单头一行写选中几张：张数变了，弹过的菜单作废（GridMenuState）。比张数不比整个集合（⌘A 以后几千个 id）：
        // 张数没变、换了几张时，要么右键的这一格自己选上 / 取消了（格子重算，菜单跟着重建），要么标题本来就一样。
        .onChange(of: selectedIDs.count) { menuState.bump() }
        // sheet 的底跟主题（themedSheet，TA-04）：以前露的是 sheet 窗口的系统灰。
        .sheet(isPresented: $showJPEGSheet) { jpegExportSheet.themedSheet() }
        .sheet(isPresented: $showISOSheet) { isoExportSheet.themedSheet() }
        .sheet(isPresented: $showHighlightsSheet) { highlightsSheet.themedSheet() }
        .sheet(isPresented: $showClientImport) { ClientImportSheet(store: store, isPresented: $showClientImport).themedSheet() }
        .sheet(isPresented: $showBodyClock) { BodyClockSheet(store: store, isPresented: $showBodyClock).themedSheet() }
        .confirmationDialog(acceptTitle, isPresented: $showAcceptAllConfirm) {
            Button("定案 · \(acceptPreview.rejects) 张设为废片") {
                let scope = acceptScope
                withAnimation(AppMotion.reverdict) { _ = store.acceptAllRecommendations(inChapter: scope) }
                selectedIDs.removeAll()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(acceptMessage)
        }
        .confirmationDialog(trashTitle, isPresented: $showTrashConfirm) {
            // 默认只移不在拼图里的；拼图页、印样帧、方案里用到的另给一个按钮（做过「按卷出印样」整场废片都在页上，
            // 默认那项是 0 张，只剩这一个）。
            if store.trashableRejectCount > 0 {
                Button("移到废纸篓", role: .destructive) { store.trashRejects() }
            }
            if store.collageProtectedRejectCount > 0 {
                Button(trashAlsoCollageTitle, role: .destructive) { store.trashRejects(includeCollage: true) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(trashMessage)
        }
        .confirmationDialog(
            "清除全部 \(store.recentSessions.count) 条历史记录？",
            isPresented: $showClearRecentsConfirm
        ) {
            Button("清除", role: .destructive) { store.clearRecentSessions() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将释放约 \(BatchStore.sizeText(store.totalSessionBytes)) 磁盘空间。" +
                 "会永久删掉这些拍摄在选片工具里的全部记录：预览图、判决和人工改判、客户选中、拼图工程和存着的方案，删了找不回来。" +
                 "照片本身不动，已经写出去的 XMP、导出的 JPG 也不动；重新打开这些文件夹需要再分析一次。" +
                 "只想腾空间、判决和拼图留着的，用「移除历史记录」里的单场 (只清预览图)。" +
                 "更早掉出菜单的拍摄只清预览图，判决、拼图照旧留着。")
        }
    }

    // MARK: - 存储卡导入：导完待打开的横幅、导入出的问题

    /// 用户正在干别的（挑片、审片、看大图、开着导出框 / 确认框 / 选文件夹）：导完别自动切场次 ——
    /// 确认框底下换了场次，「移到废纸篓」「接受推荐」就落到新文件夹上了（审查发现）。
    private var busyWithPhotos: Bool {
        reviewMode || pickRequest != nil || inspectedID != nil || modalPanelOpen
            || showJPEGSheet || showISOSheet || showHighlightsSheet || showClientImport
            || showTrashConfirm || showAcceptAllConfirm || showClearRecentsConfirm
    }

    private func openFinishedImportIfIdle() {
        store.openFinishedImportIfReady(userBusy: busyWithPhotos)
    }

    /// 「文件」菜单三项能不能点（FileMenuCommands.swift）。对时面板开着也算忙：选文件夹、导出框别叠在它上面。
    private var menuFlags: BatchMenuState.Flags {
        BatchMenuState.Flags.make(running: store.isRunning, hasFolder: store.photoDir != nil, empty: store.items.isEmpty,
                                  busy: busyWithPhotos || showBodyClock)
    }

    /// 菜单项点了：灰着的按不到，这里照现在的状态再看一遍（同步慢一拍时不出错）。动作和顶栏那几个按钮一样。
    private func runMenuCommand(_ command: BatchMenuCommand) {
        let flags = menuFlags
        switch command {
        case .openFolder:
            if flags.canOpen { pickFolder() }
        case .analyze:
            if flags.canAnalyze { store.runAnalysis() }
        case .exportJPEG:
            if flags.canExport { showJPEGSheet = true }
        }
    }

    /// busyWithPhotos 拆成三样给实时桥（§9.6b 第二轮改）：sheet 和确认框（另加对时面板）、连拍挑选、审片 / 检视器。
    private var liveFlags: BatchStore.LiveUIFlags {
        let exports = showJPEGSheet || showISOSheet || showHighlightsSheet || showClientImport || showBodyClock
        let confirms = showTrashConfirm || showAcceptAllConfirm || showClearRecentsConfirm
        let sheet: Bool = modalPanelOpen || exports || confirms
        return BatchStore.LiveUIFlags(sheet: sheet, pick: pickRequest != nil, viewing: reviewMode || inspectedID != nil)
    }

    /// AI 的「在 app 里定位照片」（cull_show_photos，§9.3）：选中这些（或者只移焦点）、滚过去。只改视图状态：不改判决、
    /// 不改筛选、不开检视器；被当前筛选藏起来的不选，报回去（hidden_by_filter）。场次换了的请求不认。
    private func applyViewRequest(_ proxy: ScrollViewProxy) {
        guard let request = store.viewRequest else { return }
        store.viewRequest = nil
        guard store.photoDir != nil, request.session == store.sessionDir.lastPathComponent else { return }
        let ids = request.ids.filter { store.item(withID: $0) != nil }
        let visible = Set(visibleIDs)
        let shown = ids.filter { visible.contains($0) }
        // 要的一张都看不见（被筛选藏起来、折在连拍里）：用户原来的选中不动，只报回去
        if request.select && !shown.isEmpty { selectedIDs = Set(shown) }
        if let first = shown.first {
            focusedID = first
            lastVisitedTake = store.item(withID: first)?.take
            DispatchQueue.main.async { scrollGrid(proxy, first, anchor: .center) }
        }
        store.viewApplied = BatchStore.ViewApplied(token: request.token, selected: request.select ? shown : [],
                                                   focus: shown.first, hidden: ids.filter { !visible.contains($0) })
    }

    @ViewBuilder
    private var importBanner: some View {
        CardVideoBanner(lane: store.videoLane)
        CardDoneBanner(store: store)
        if let done = store.finishedImport {
            HStack(spacing: 10) {
                Image(systemName: "sdcard.fill").foregroundStyle(AppPalette.pick)
                Text(finishedImportText(done)).font(.callout)
                Spacer()
                Button(done.analyze ? "打开并分析" : "打开") { store.openFinishedImport() }
                    .controlSize(.small)
                    .disabled(store.isRunning)
                Button { store.finishedImport = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(AppPalette.secondary)
                    .help("不打开（以后从「选择文件夹…」打开这个文件夹也行）")
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(AppPalette.pick.opacity(0.12))
        }
        if let notice = store.importNotice {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(AppPalette.warning)
                Text(notice).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer()
                Button { store.importNotice = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(AppPalette.secondary)
                    .help("知道了（关掉这条提醒）")
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(AppPalette.warning.opacity(0.14))
        }
        // 直接把存储卡当一场打开（审查 S07）：卡上的东西一个不动，给导入的入口。
        if store.isCardSession {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "sdcard").foregroundStyle(AppPalette.warning)
                Text(cardSessionText).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("从存储卡导入...") {
                    NotificationCenter.default.post(name: .cardImportRequested, object: nil)
                }
                .controlSize(.small)
                .disabled(store.isRunning)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(AppPalette.warning.opacity(0.10))
        }
    }

    private var cardSessionText: String {
        let head = "\(store.cardSession.subject)：可以看片、改判，但移废片、写 XMP、高 ISO 复制、导出和复制原片到卡上都关了，卡上的东西一个不动。"
        let tail = "要正式选片先导入这张卡（复制到电脑、逐个校验过再分析）—— 在卡上做的改判不会跟到导入后的那一场。"
        return head + tail
    }

    private func finishedImportText(_ done: CardImporter.FinishedImport) -> String {
        "存储卡导入完成：\(done.shots) 张在 " + CardImporter.displayPath(done.folder)
    }

    // MARK: - Top bar (workflow-ordered: source → analyze → view → review → export)

    /// 顶栏按宽度分三档（优化分析 2026-11-10 U4）。以前只有一档，约要 1180pt：窄了以后「重新分析」截成「重…」、
    /// 「挑连拍 5 场」截成「…」，更窄两头的按钮出界（13 寸分屏会碰到）。
    enum BarTier: Int {
        /// 全写出来。
        case full
        /// 去字留图标：重新分析、客户、挑连拍、导出只剩图标（挑连拍带场数）。
        case icons
        /// 再把不常用的（排序、客户、复盘、右栏开关）收进「⋯」。
        case menu
    }

    /// 现在用哪一档：全写放得下就全写，不然去字，再不然收进「⋯」。两档各要多宽是量出来的（barProbes），
    /// 不写死数：两套系统外观（发版的 15、本机的 26）控件宽度不一样，文件夹名、客户选中张数、待处理场数也会变。
    private var barTier: BarTier {
        // 还没量到（第一帧）：先全写。
        guard barWidth > 0, fullBarWidth > 0, iconsBarWidth > 0 else { return .full }
        let room = barWidth - 24  // 左右 padding 12 × 2
        if fullBarWidth <= room { return .full }
        return iconsBarWidth <= room ? .icons : .menu
    }

    private var topBar: some View {
        BatchPerf.body("顶栏")
        return topBarContent(tier: barTier, live: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(AppPalette.bar)
            .background(GeometryReader { geo in
                Color.clear.onChange(of: geo.size.width, initial: true) { barWidth = geo.size.width }
            })
            .background(alignment: .leading) { barProbes }
    }

    /// 量「全写」「去字」两档各要多宽：两份不画出来、点不到、不带快捷键和弹出框的顶栏（文件夹按钮按最窄的 110 算）。
    /// 按 TopBarProbe.Key 比：影响宽度的那几样没变就不重算（方向键、改判都不动它）。
    private var barProbes: some View {
        let key = TopBarProbe.Key(running: store.isRunning, empty: store.items.isEmpty, hasFolder: store.photoDir != nil,
                                  clientPicks: store.clientPickCount, clientFilter: store.clientPickFilter,
                                  pending: pendingInScope, chapter: store.activeChapterFilter != nil,
                                  sort: store.sortOrder.rawValue, sortWidth: sortPickerWidth)
        return ZStack(alignment: .leading) {
            TopBarProbe(key: key, content: { AnyView(topBarContent(tier: .full, live: false)) },
                        onWidth: { fullBarWidth = $0 })
                .equatable()
            TopBarProbe(key: key, content: { AnyView(topBarContent(tier: .icons, live: false)) },
                        onWidth: { iconsBarWidth = $0 })
                .equatable()
        }
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 顶栏的内容。`live` = 真的那一份；false = 量宽度用的替身（barProbes）：菜单里不放东西、不挂快捷键和弹出框。
    private func topBarContent(tier: BarTier, live: Bool) -> some View {
        HStack(spacing: 10) {
            folderMenu(live: live)
            analyzeButton(tier: tier)

            ThemedDivider(vertical: true).frame(height: 16)

            Picker("视图", selection: $gridMode) {
                ForEach(GridMode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 150)
            // 两种模式都有判决筛选。分组模式下「只看精选」= 每场只剩那一张，
            // 交付前过一遍最终选片正好用它。
            Picker("筛选", selection: $store.verdictFilter) {
                Text("全部").tag(Verdict?.none)
                // 精选 / 可用 / 废片：和数字键 1 / 2 / 3、网格分区同一个顺序（以前是反的）。
                ForEach(Verdict.allCases.reversed(), id: \.self) { v in
                    Text(v.rawValue).tag(Verdict?.some(v))
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 204)
            // 最窄一档：「客户」没导入过客户选择时收进「⋯」；导入过的（分体按钮，点字是「只看客户选中」）留着。
            if tier != .menu || clientIsSplit {
                clientMenu(tier: tier, live: live)
            }
            if tier != .menu {
                if live {
                    sortPicker
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                        .background(GeometryReader { geo in
                            Color.clear.onChange(of: geo.size.width, initial: true) {
                                if geo.size.width > 40 { sortPickerWidth = geo.size.width }
                            }
                        })
                        .help("排序：网格内的顺序按拍摄时间 (双机位混排也按时间)、按文件名或按评分")
                } else {
                    // 菜单式的 Picker 要等一拍才撑到选中那一项的宽度（先是 32pt），藏着的替身里一直不撑：按真的那个量到的宽度占位。
                    Color.clear.frame(width: sortPickerWidth, height: 1)
                }
            }

            Spacer()

            // 顶栏右边分三档（以前十来个一样灰的按钮排一行，下一步「开始挑选」却是状态栏里一行 10pt 的橙字）：
            //   不带框的图标 = 撤销、复盘、右栏开关；带框的字 = 审片、导出；琥珀色 = 现在该做的那一步（还有连拍没挑时才有）。
            // 全选（⌘A）不占地方：只留快捷键（菜单栏、快捷键一览里都写着）。
            HStack(spacing: 2) {
                Button { store.undoLastOverride() } label: { Image(systemName: "arrow.uturn.backward").frame(width: 22, height: 20) }
                    .barShortcut("z", .command, live: live)
                    .disabled(!store.canUndoOverride)
                    .help("撤销上一步：改判、导入 / 清除客户选中、按机身对时 (⌘Z)")
                if tier != .menu {
                    Button { showStatsPopover = true } label: { Image(systemName: "chart.bar.xaxis").frame(width: 22, height: 20) }
                        .disabled(store.items.isEmpty)
                        .barStatsPopover(live ? $showStatsPopover : .constant(false)) { statsPopover }
                        .help("复盘：按焦段 / ISO 的出片率统计")
                        .accessibilityLabel("复盘")
                    Button { toggleControls() } label: {
                        Image(systemName: "sidebar.right").frame(width: 22, height: 20)
                    }
                    .barShortcut("s", [.command, .option], live: live)
                    .disabled(store.items.isEmpty)
                    .help(showControls ? "收起右侧筛选面板，网格更宽 (⌥⌘S)" : "显示右侧筛选面板 (⌥⌘S)")
                }
            }
            .buttonStyle(.borderless)
            // 不带框的图标是中性灰：琥珀色只留给右边那一个主按钮。
            .tint(AppPalette.ink.opacity(0.78))
            .background {
                if live {
                    Button("全选") { selectedIDs = Set(visibleItems.map(\.id)) }
                        .keyboardShortcut("a", modifiers: .command)
                        .disabled(store.items.isEmpty)
                        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                    // 最窄一档右栏开关在「⋯」里：快捷键照旧。
                    if tier == .menu {
                        Button("右栏") { toggleControls() }
                            .keyboardShortcut("s", modifiers: [.command, .option])
                            .disabled(store.items.isEmpty)
                            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                    }
                }
            }
            if tier == .menu {
                overflowMenu(live: live)
            }
            Button("审片") { enterReview() }
                .barShortcut("f", [], live: live)
                .disabled(store.items.isEmpty)
                .help("全屏逐张审片 · F 进入 · 1精选 2可用 3废片 0恢复")
            if pendingInScope > 0, !store.isRunning {
                Button { startPicking() } label: {
                    Label(pickTitle(tier: tier), systemImage: "rectangle.stack")
                }
                .buttonStyle(.accentProminent)
                .help("挑连拍：还有 \(pendingInScope) 场连拍留着 2 张以上没淘汰。一组一组过 (C)：整组并排上台，点一张 = 只留它，⏎ 确认并跳下一组；"
                      + "按 D 在网格里跳到下一个")
                .accessibilityLabel("挑连拍 \(pendingInScope) 场")
            }

            Menu {
                if live { exportMenuItems } else { Button("-") {} }
            } label: {
                if tier == .full {
                    Label("导出", systemImage: "square.and.arrow.up")
                } else {
                    Image(systemName: "square.and.arrow.up")
                }
            }
            .fixedSize()
            .help("导出：写 XMP、导出 JPG、精华 Top N、高 ISO RAW")
            .accessibilityLabel("导出")
        }
    }

    /// 琥珀主按钮上的字：全写「挑连拍 5 场」，去字以后只剩图标和场数。
    private func pickTitle(tier: BarTier) -> String {
        if tier == .full { return (store.activeChapterFilter != nil ? "本章" : "") + "挑连拍 \(pendingInScope) 场" }
        return "\(pendingInScope) 场"
    }

    private func toggleControls() {
        withAnimation(AppMotion.animation(.easeInOut(duration: 0.2))) { showControls.toggle() }
    }

    private var sortPicker: some View {
        Picker("排序", selection: $store.sortOrder) {
            ForEach(BatchStore.SortOrder.allCases, id: \.self) { s in
                Text(s.rawValue).tag(s)
            }
        }
    }

    /// 文件夹按钮（打开、导卡、移废片、最近的场次、重新定位、移除历史记录）。
    private func folderMenu(live: Bool) -> some View {
        Menu {
            if live { folderMenuItems } else { Button("-") {} }
        } label: {
            Label(store.photoDir?.lastPathComponent ?? "选择文件夹",
                  systemImage: "folder")
                .lineLimit(1)
                .truncationMode(.middle)
        }
        // Capped: `.fixedSize()` let a long Chinese folder name push 撤销/
        // 审片/导出 off the right edge of a 1280pt window.
        // 保底 110：窄窗口里别的控件把它挤得只剩「f…」，连是哪场拍摄都看不出。
        // 量宽度的替身按保底的 110 算：先让文件夹名收窄，放不下了才去字。
        .frame(minWidth: 110, maxWidth: live ? 260 : 110)
        .fixedSize(horizontal: false, vertical: true)
        // 处理中换文件夹会污染网格并让"重新分析"卡死，store 里也有守卫兜底。
        .disabled(store.isRunning)
        .help(store.isRunning ? "正在处理中，先取消再切换文件夹"
                              : (store.photoDir?.path ?? "选择一场拍摄的照片文件夹"))
        // Folders get deleted in Finder while the app sits open — recheck on
        // the way back in so the menu isn't showing yesterday's truth.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            if live { store.refreshSessionAvailability() }
        }
    }

    /// 在访达里选中最近那份导入清单（没导过卡就说一声）。
    private func revealImportManifests() {
        let folder = ImportManifest.folder(in: store.dataDir)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".csv") }
        guard let latest = names.max() else {
            store.lastError = "还没有导入清单：1.36 起，每次从存储卡导入都会记一份"
            return
        }
        AppRuntime.revealInFinder([folder.appendingPathComponent(latest)])
    }

    @ViewBuilder private var folderMenuItems: some View {
        Button("选择文件夹...") { pickFolder() }
        // 插卡时会自己问；这条给「卡早就插着、当时点了不导入」的时候用。
        Button("从存储卡导入...") {
            NotificationCenter.default.post(name: .cardImportRequested, object: nil)
        }
        Button("看导入清单") { revealImportManifests() }
            .help("每次导卡都记一份：导了哪些文件、多大、SHA-256（CSV，在访达里打开那个文件夹）")
        // 「废片移到废纸篓」从「导出」挪到这里（优化分析 NU5）：它动的是这一场文件夹里的原片，和打开、导卡、重新定位、
        // 移除历史记录是一类（Lightroom 的「删除被拒绝的照片」也在图库 / 照片菜单，不在导出里）；「导出」只留往外写文件的。
        // 顶栏在 1280pt 已经挤满，不另加按钮。
        Divider()
        trashMenuButton
        if !store.recentSessions.isEmpty {
            Divider()
            ForEach(store.recentSessions) { session in
                let missing = store.missingSessionKeys.contains(session.key)
                Button("\(session.name) · \(session.photoCount) 张\(missing ? " (文件夹已不存在)" : "")") {
                    store.switchSession(to: URL(fileURLWithPath: session.path))
                }
            }
            // 找不到照片文件夹的那几场（挪到了别的盘、卷名变了）：指给它现在的位置，判决、拼图接着用（审查 S04）。
            // NSMenu 的一行挂不了右键菜单，和下面「移除历史记录」一样放子菜单。
            let missingSessions = store.recentSessions.filter { store.missingSessionKeys.contains($0.key) }
            if !missingSessions.isEmpty {
                Menu("重新定位文件夹...") {
                    Text("照片挪到了别处：指给它现在的位置，判决、拼图接着用")
                    ForEach(missingSessions) { session in
                        Button("\(session.name) · \(session.photoCount) 张...") { relocateSession(session) }
                    }
                }
            }
            Divider()
            // NSMenu items can't carry their own context menu, so removal
            // lives in a submenu rather than a right-click on each row.
            // 缓存体积在这里显示：预览图约 190KB/张，15 场大拍摄能到几个 GB，
            // 而菜单本来完全看不出占了多少盘。只报移除真会释放的（预览图 + 拼图蒙版）。
            // 单场移除只清预览：判决、客户选中、拼图和方案留着（审查 S06：以前点一下整场永久删掉）。
            Menu("移除历史记录 (可释放 \(BatchStore.sizeText(store.totalSessionBytes)))") {
                Text("只清预览图，判决、客户选中、拼图和方案都留着")
                ForEach(store.recentSessions) { session in
                    let bytes = store.sessionSizes[session.key] ?? 0
                    Button("\(session.name) · \(session.photoCount) 张 · 释放 \(BatchStore.sizeText(bytes))") {
                        store.removeSession(session)
                    }
                }
                Divider()
                Button("全部清除...", role: .destructive) { showClearRecentsConfirm = true }
            }
        }
    }

    /// 开始分析 / 重新分析 / 取消。去字以后「重新分析」只剩图标；「开始分析」「取消」是这时候唯一要点的，字留着。
    @ViewBuilder private func analyzeButton(tier: BarTier) -> some View {
        if store.isRunning {
            Button("取消") { store.cancel() }
        } else if store.items.isEmpty {
            // 第一次打开：琥珀色的「开始分析」只留网格正中那一个（emptyState），这里是普通按钮（U7）。
            Button("开始分析") { store.runAnalysis() }
                .disabled(store.photoDir == nil)
                .help("原生引擎分析全部照片 (锐度/闭眼/曝光/连拍分组)")
        } else {
            // 分析过了就不再是主按钮：以前分析完它还是醒目的蓝色，像是「下一步」，容易误点重跑。
            Button { store.runAnalysis() } label: {
                if tier == .full {
                    Text("重新分析")
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .disabled(store.photoDir == nil)
            .help("重新分析：只分析新增或改动过的照片，没动过的直接沿用（拷进了新照片时用）")
            .accessibilityLabel("重新分析")
        }
    }

    @ViewBuilder private var exportMenuItems: some View {
        // 写过一次以后整场那一项叫「全部重写」：补被删掉、被别的软件整份覆盖的 sidecar；平常只写改了的（下一项、状态栏）。
        Button(store.hasWrittenXMP ? "全部重写 XMP (LR/C1 可读)" : "写入 XMP (LR/C1 可读)") { store.exportXMP(.all) }
            .disabled(store.items.isEmpty || store.isRunning)
        if store.xmpStaleCount > 0 {
            Button("只更新改了的 \(store.xmpStaleCount) 张 XMP") { store.exportXMP(.changed) }
                .disabled(store.isRunning)
        }
        // 没有精选也能导选中的、客户选中的（面板上选范围，UX-03）：只在一张照片都没有时灰掉。
        Button("导出 JPG...") { showJPEGSheet = true }
            .disabled(store.items.isEmpty || store.isRunning)
        Button("精华 Top N (JPG)...") { showHighlightsSheet = true }
            .disabled(store.items.isEmpty || store.isRunning)
        Button("导出高 ISO RAW (降噪)...") { showISOSheet = true }
            .disabled(store.items.isEmpty || store.isRunning)
    }

    /// 最窄一档的「⋯」：排序、客户（没导入过客户选择时）、复盘、右栏开关。复盘的弹出框从这个按钮底下出来。
    private func overflowMenu(live: Bool) -> some View {
        Menu {
            if live {
                sortPicker.pickerStyle(.inline)
                Divider()
                if !clientIsSplit {
                    Menu("客户") { clientMenuItems }
                }
                Button("复盘：按焦段 / ISO 的出片率...") { showStatsPopover = true }
                    .disabled(store.items.isEmpty)
                Button(showControls ? "收起右侧筛选面板 (⌥⌘S)" : "显示右侧筛选面板 (⌥⌘S)") { toggleControls() }
                    .disabled(store.items.isEmpty)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .barStatsPopover(live ? $showStatsPopover : .constant(false)) { statsPopover }
        .help("更多：排序、客户选片、复盘、右侧筛选面板")
        .accessibilityLabel("更多")
    }

    /// 导入过客户选择（或者开着「只看客户选中」）：「客户」是分体按钮，点字 = 只看客户选中。
    private var clientIsSplit: Bool { store.clientPickCount > 0 || store.clientPickFilter }

    /// 「客户 ▾」（优化分析 NU5）：确认表 → 导入客户选择 → 清除 → 复制文件名 / 复制原片，以前挂在「导出」第二段（「导入」
    /// 要到「导出」里找）。放在原来「客户选中 N」开关的位置：导入过客户选择以后它是分体按钮 —— 点字还是「只看客户选中」的开关
    /// （紫色实心 = 开着，和判决筛选叠加），点 ▾ 是菜单。开关、菜单分成两个按钮在 1280pt 的窗口里放不下（量过：有客户选中时
    /// 文件夹名、「重新分析」被挤出窗口，「导出」被截掉）。去字以后：没导入过的只剩一颗心，导入过的是心 + 张数。
    @ViewBuilder private func clientMenu(tier: BarTier, live: Bool) -> some View {
        if clientIsSplit {
            Menu {
                if live { clientMenuItems } else { Button("-") {} }
            } label: {
                Label {
                    Text(tier == .full ? "客户选中 \(store.clientPickCount)" : "\(store.clientPickCount)")
                } icon: {
                    // 菜单按钮上的图默认按模板画（统统一个颜色）：开着时用调色板画成紫色的实心，关着是空心 —— 看得出筛选开没开。
                    if store.clientPickFilter {
                        Image(systemName: "heart.fill").symbolRenderingMode(.palette).foregroundStyle(AppPalette.client)
                    } else {
                        Image(systemName: "heart")
                    }
                }
            } primaryAction: {
                store.clientPickFilter.toggle()
            }
            .fixedSize()
            .help("客户选中 \(store.clientPickCount) 张。点字：只看客户选中的照片（紫色实心 = 开着，和左边的判决筛选叠加；没选中照片时，复制文件名、复制原片就按这个范围）。"
                  + "点 ▾：选片确认表、导入客户选择、清除客户选中、复制文件名、复制原片")
            .accessibilityLabel("客户选中 \(store.clientPickCount)")
        } else {
            Menu {
                if live { clientMenuItems } else { Button("-") {} }
            } label: {
                if tier == .full {
                    Label("客户", systemImage: "heart")
                } else {
                    Image(systemName: "heart")
                }
            }
            .fixedSize()
            .help("客户选片：导出选片确认表发给客户，导入客户的选择（紫心），复制文件名、复制原片给修图")
            .accessibilityLabel("客户")
        }
    }

    // MARK: - Bottom status bar (the ONE home for stats + progress)

    private var statusBar: some View {
        BatchPerf.body("状态栏")
        let counts = store.verdictCounts
        let total = store.items.count
        let rejectPct = total > 0 ? Int(Double(counts.reject) / Double(total) * 100) : 0
        return HStack(spacing: 12) {
            if total > 0 {
                Text("共 \(total) · 精选 \(counts.pick) · 可用 \(counts.usable) · 废片 \(counts.reject) (\(rejectPct)%) · 出片 \(counts.pick + counts.usable) (\(100 - rejectPct)%)")
                    .font(.caption).monospacedDigit()
                if pendingInScope == 0 && burstTakesInScope > 0 {
                    // 下一步提示：连拍都定完了，接下来通常是逐张过一遍留下的。
                    Text((store.activeChapterFilter != nil ? "本章" : "") + "连拍都挑完了 · F 审片")
                        .font(.caption).foregroundStyle(AppPalette.pick)
                        .help("按 F 进审片模式逐张过一遍留下的，然后在右上角「导出」写 XMP 或导出 JPG")
                }
                // 「待处理 N 场连拍」的入口挪到顶栏右边的琥珀色按钮（两种视图都在）。
                if store.manualOverrideCount > 0 {
                    Text(store.manualOverrideLabel)
                        .font(.caption).foregroundStyle(AppPalette.secondary)
                }
                if store.clientPickCount > 0 {
                    Label("客户选中 \(store.clientPickCount)", systemImage: "heart.fill")
                        .font(.caption).foregroundStyle(AppPalette.client)
                        .help("导入的客户选择（紫心）。点顶栏「客户选中」只看这些，它的 ▾ 里复制文件名、复制原片到精修文件夹")
                }
                if store.bodies.count >= 2 { bodyClockHint }
            }
            // 上次写 XMP 之后又改了判决：Lightroom / C1 那边还是旧的，提醒一下、点一下就重写。
            if store.xmpStaleCount > 0 {
                Button { store.exportXMP(.changed) } label: {
                    Label(xmpStaleLabel, systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption).foregroundStyle(AppPalette.warning)
                }
                .buttonStyle(.plain)
                .disabled(store.isRunning)
                .help(xmpStaleHelp)
            }
            if store.unparsedCount > 0 {
                // Photos the engine couldn't read are invisible in the grid;
                // without this the folder silently has more photos than shown.
                // 解不开的、上次取消分析时还没轮到的都算（EC-01）：「未能解析」只说得通前一种，这里两种都说。
                Label("\(store.unparsedCount) 张没进网格", systemImage: "questionmark.square.dashed")
                    .font(.caption).foregroundStyle(AppPalette.warning).lineLimit(1)
                    .help(unparsedHelp)
            }
            // 解得出来但文件不完整的：在网格里、已判废片，这条一直挂着 —— 别以为卡上的原片没问题就格式化了。
            if let corrupt = store.reasonCounts["文件损坏"] {
                Label("\(corrupt) 张文件损坏", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(AppPalette.warning).lineLimit(1)
                    .help("这 \(corrupt) 张文件不完整 (没写完整、解出来缺的那截是灰的，多半是读卡出错或拷贝中断)，已判废片。卡先别格式化，从卡上重新拷一次再分析")
            }
            // RAW+JPG 里只是 JPG 坏了：按 RAW 判的、没判废，可这张卡上的拷贝出过错 —— 也一直挂着。
            if !store.brokenPairNames.isEmpty {
                Label("\(store.brokenPairNames.count) 张 JPG 坏了（RAW 可用）", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(AppPalette.warning).lineLimit(1)
                    .help(brokenPairHelp)
            }
            // 读不了的、链接进来的子文件夹：里面的照片根本没列进来，不说的话看着像「全分析完了」。
            if !store.skippedFolders.isEmpty {
                Label("\(store.skippedFolders.count) 个子文件夹没读", systemImage: "folder.badge.questionmark")
                    .font(.caption).foregroundStyle(AppPalette.warning).lineLimit(1)
                    .help(skippedFoldersHelp)
            }
            // 章节警告收成一条：长场次里几十章，一条一个会把状态栏挤爆。全文在提示里，时间轴上有三角标。
            if let first = store.chapterWarnings.first {
                let all = store.chapterWarnings
                // 整章全灭（漏交）比「留得少」严重：有就先说它，红色，别藏在提示里。
                let wiped = store.chapterSegments.filter { $0.allRejected && !$0.undated }.count
                let thin = all.count - wiped
                let summary = wiped > 0
                    ? "\(wiped) 个章节全部被淘汰" + (thin > 0 ? "，\(thin) 个留得太少" : "")
                    : "\(all.count) 个章节留得太少（时间轴上标了三角）"
                Label(all.count == 1 ? first : summary, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(wiped > 0 ? AppPalette.reject : AppPalette.warning).lineLimit(1)
                    .help(all.joined(separator: "\n"))
            }
            if let error = store.lastError {
                // 点一下弹出全文（可选中、复制）和最近的提示（ErrorNotice，审查 D03）。
                ErrorNotice(text: error, source: .batch) { store.lastError = nil }
            }
            Spacer()
            // AI 刚在这一页做了什么（改判、撤销改判，§9.4.3 第 11 步；10 s 后自己消失）。放状态栏不放顶栏（顶栏在 1280pt
            // 已经挤满），和拼图页状态栏的提示同一个位置、同一个样子：一行放不下就截掉尾巴（悬停看全文）。没有 AI 时这里什么都没有。
            if let notice = store.externalNotice {
                Text(notice).font(.caption).foregroundStyle(AppPalette.secondary)
                    .lineLimit(1).truncationMode(.tail).help(notice)
            }
            if !store.progressText.isEmpty {
                Text(store.progressText).font(.caption).foregroundStyle(AppPalette.secondary)
                    .lineLimit(1)
            }
            if let fraction = store.progressFraction {
                ProgressView(value: fraction).frame(width: 140)
            }
            Slider(value: $thumbSize, in: 90...260)
                .frame(width: 100)
                .help("缩略图大小 (- / =)")
                .accessibilityLabel("缩略图大小")  // 读屏软件念得出是哪根（UX-12）
            ThemeButton()
            Button { showShortcuts.toggle() } label: { Image(systemName: "keyboard") }
                .buttonStyle(.plain)
                .foregroundStyle(AppPalette.secondary)
                .help("快捷键一览 (?)")
                .popover(isPresented: $showShortcuts, arrowEdge: .top) { ShortcutsPanel() }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(AppPalette.bar)
    }

    /// 双机位才有：「2 台机身」，点开按机身对时。对过的标出来（排序、章节已经按对过的时间排）。
    private var bodyClockHint: some View {
        let adjusted = store.bodies.contains { $0.offset != 0 }
        let title = "\(store.bodies.count) 台机身" + (adjusted ? " · 已对时" : "")
        return Button { showBodyClock = true } label: {
            Label(title, systemImage: "camera.on.rectangle")
                .font(.caption).foregroundStyle(AppPalette.secondary)
        }
        .buttonStyle(.plain)
        .help("这一场有 \(store.bodies.count) 台机身（同型号的按序列号分开），连拍的「场」各分各的。两台的钟不准时点这里对时")
    }

    // MARK: - JPG export sheet

    private var jpegOptions: Binding<DeliveryOptions> {
        Binding(get: {
            DeliveryOptions.load(jpegDeliveryRaw,
                                 defaults: .jpegExport(legacyMaxPixel: jpegMaxPixel, legacyQuality: jpegQuality))
        }, set: { jpegDeliveryRaw = $0.stored })
    }

    private var highlightsOptions: Binding<DeliveryOptions> {
        Binding(get: {
            DeliveryOptions.load(highlightsDeliveryRaw, defaults: .highlights(legacyMaxPixel: highlightsMaxPixel))
        }, set: { highlightsDeliveryRaw = $0.stored })
    }

    private var jpegExportSheet: some View {
        let options = jpegOptions
        let choices = jpegScopeChoices
        let scope = JPEGScopeChoice.resolve(jpegScope, in: choices, includeUsable: jpegIncludeUsable)
        let count = choices.first { $0.scope == scope }?.count ?? 0
        let preview = store.jpegNamePreview(options.wrappedValue, includeUsable: jpegIncludeUsable, ids: jpegScopeIDs(scope))
        return VStack(alignment: .leading, spacing: 14) {
            Text("导出 JPG").font(.headline)
            JPEGScopeRow(choices: choices, selection: jpegScopeBinding)
            DeliveryOptionsSection(options: options, namePreview: preview)
            JPEGPresetSection(presets: jpegPresets, options: options)
            Toggle("覆盖已存在的同名文件", isOn: $jpegOverwrite)
                .help("关闭时旧文件一个不动 (防止覆盖客户已精修的文件)：目标里有上次导出的照片，这次放进里面的新文件夹；" +
                      "别的同名文件另存为 -2、-3")
            Text(jpegPresets.countLine(count))
                .font(.caption).foregroundStyle(AppPalette.secondary)
            if let note = store.jpegPreviousNote(options: options.wrappedValue, sets: jpegPresets.checkedSets,
                                                 includeUsable: jpegIncludeUsable, ids: jpegScopeIDs(scope),
                                                 overwrite: jpegOverwrite) {
                Text(note).font(.caption).foregroundStyle(AppPalette.warning).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消") { showJPEGSheet = false }
                Button("其他文件夹...") {
                    showJPEGSheet = false
                    exportJPEGs(to: nil)
                }
                .disabled(count == 0)
                Button(jpegPresets.exportTitle) {
                    showJPEGSheet = false
                    exportJPEGs(to: store.defaultJPEGExportFolder)
                }
                .buttonStyle(.accentProminent)
                .disabled(count == 0 || store.defaultJPEGExportFolder == nil)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            jpegScope = JPEGScopeChoice.defaultScope(selected: selectedIDs.count, includeUsable: jpegIncludeUsable)
        }
    }

    /// 「范围」那一行的选择：选精选 / 精选 + 可用时顺手记住（以前那个「包含可用」开关存的就是它）。
    private var jpegScopeBinding: Binding<JPEGExportScope> {
        Binding(get: {
            JPEGScopeChoice.resolve(jpegScope, in: jpegScopeChoices, includeUsable: jpegIncludeUsable)
        }, set: { scope in
            jpegScope = scope
            if scope == .picks || scope == .picksUsable { jpegIncludeUsable = scope == .picksUsable }
        })
    }

    /// 面板上列哪几档、各几张（UX-03）。当前筛选的张数和「客户」菜单共用一个记着的数（8000 张扫一遍是一整页重绘里最贵的）。
    private var jpegScopeChoices: [JPEGScopeChoice] {
        let counts = store.verdictCounts
        let chapter = store.activeChapterFilter != nil
        let others = chapter || store.verdictFilter != nil || store.borderlineFilter || store.reasonFilter != nil
        var filter: JPEGScopeChoice.Filter?
        if others || store.clientPickFilter {
            let n = memo.value("filteredCount") { store.filteredCount }
            filter = JPEGScopeChoice.Filter(label: Self.scopeLabel(store: store, selected: 0, count: n), count: n,
                                            onlyClient: store.clientPickFilter && !others)
        }
        return JPEGScopeChoice.choices(picks: counts.pick, usable: counts.usable, selected: selectedIDs.count,
                                       client: store.clientPickCount, filter: filter)
    }

    /// 这一档导哪几张：nil = 按判决（精选 / 精选 + 可用，引擎自己挑）。后三档和复制原片同一套（deliveryScopeIDs）。
    private func jpegScopeIDs(_ scope: JPEGExportScope) -> [String]? {
        switch scope {
        case .picks, .picksUsable: return nil
        case .selected: return selectedInGridOrder
        case .client: return store.clientPickIDsInOrder
        case .filtered: return store.filteredItems().map(\.id)
        }
    }

    // MARK: - 精华 Top N sheet

    private var highlightsSheet: some View {
        let top = store.topPicks(highlightsCount)
        let options = highlightsOptions
        let preview = store.jpegNamePreview(options.wrappedValue, includeUsable: true, ids: top.ids, ranked: true)
        return VStack(alignment: .leading, spacing: 14) {
            Text("精华 Top N").font(.headline)
            Text("全场评分最高的 N 张（表情 > 近似重复里明显更糊的靠后 > 人脸质量 > 锐度），精选优先、不够从可用里补。当天发客户/朋友圈的那一把。")
                .font(.caption).foregroundStyle(AppPalette.secondary)
            Stepper("张数：\(highlightsCount)", value: $highlightsCount, in: 5...100, step: 5)
            DeliveryOptionsSection(options: options, namePreview: preview, tokensHint: DeliveryNaming.rankTokenHint)
            Text(top.fromUsable > 0
                 ? "精选只有 \(top.ids.count - top.fromUsable) 张，从可用里按评分补了 \(top.fromUsable) 张"
                 : "共 \(top.ids.count) 张，全部来自精选")
                .font(.caption).foregroundStyle(top.fromUsable > 0 ? AppPalette.warning : AppPalette.secondary)
            Text("每次导到 拍摄文件夹/\(ImageLoader.jpegExportSubfolder)/精华/ 下面一个新文件夹（Top\(top.ids.count)_日期_时间），不和上次导的混")
                .hintText()
            HStack {
                Spacer()
                Button("取消") { showHighlightsSheet = false }
                Button("导出 \(top.ids.count) 张") {
                    showHighlightsSheet = false
                    guard let base = store.defaultJPEGExportFolder else { return }
                    store.exportHighlights(count: highlightsCount, into: base.appendingPathComponent("精华"),
                                           options: options.wrappedValue)
                }
                .buttonStyle(.accentProminent)
                .disabled(top.ids.isEmpty || store.defaultJPEGExportFolder == nil)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    // MARK: - 高ISO RAW export sheet

    /// (RAW count, matching-but-JPEG-only count) under the sheet's current
    /// settings — same store query the export itself runs, so the numbers match.
    private var isoExportMatches: (raws: Int, jpegOnly: Int) {
        let matches = store.highISOMatches(minISO: isoThreshold, keepersOnly: isoKeepersOnly)
        return (matches.raws.count, matches.jpegOnly)
    }

    private var isoExportSheet: some View {
        let matches = isoExportMatches
        return VStack(alignment: .leading, spacing: 14) {
            Text("导出高 ISO RAW (降噪)").font(.headline)
            Picker("ISO ≥", selection: $isoThreshold) {
                ForEach([800, 1600, 3200, 6400, 12800], id: \.self) { iso in
                    Text("\(iso)").tag(iso)
                }
            }
            .pickerStyle(.segmented)
            Toggle("排除废片", isOn: $isoKeepersOnly)
            Text("符合条件: \(matches.raws) 个 RAW"
                 + (matches.jpegOnly > 0 ? " (另有 \(matches.jpegOnly) 张只有 JPG，不会复制)" : ""))
                .font(.caption).foregroundStyle(AppPalette.secondary)
            Text("复制 (不移动) 到 拍摄文件夹/\(ImageLoader.denoiseSubfolder)/，供 DxO PureRAW、LR AI 降噪等批量处理；该文件夹不参与分析")
                .hintText()
            HStack {
                Spacer()
                Button("取消") { showISOSheet = false }
                Button("开始复制") {
                    showISOSheet = false
                    store.exportHighISORaws(minISO: isoThreshold, keepersOnly: isoKeepersOnly)
                }
                .buttonStyle(.accentProminent)
                .disabled(matches.raws == 0)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    /// 决定网格里有哪些照片、什么顺序的视图选项（store 那边的筛选、判决由 memo 的 revision 管）。
    private var viewKey: GridMemo.ViewKey {
        GridMemo.ViewKey(byGroup: gridMode == .byGroup, showSingles: showSingles, pendingOnly: pendingTakesOnly,
                         sortByScore: takeSortByScore, expanded: expandedTakes)
    }

    /// Grid order under the current filter — shared by keyboard nav and inspector paging.
    private var visibleItems: [BatchItem] {
        memo.value("visible", key: viewKey) {
            if gridMode == .byGroup {
                // 每场一行、行内按拍摄顺序，单张区展开了就接在最后 —— 键盘 ←/→ 和检视器翻页走的
                // 就是这个顺序（收起的单张不在里面：看不见的照片不该被翻到）。
                return groupedItems.flatMap(\.members) + (showSingles ? singleItems : [])
            }
            let ordered = [Verdict.pick, .usable, .reject].flatMap { sectionItems($0) }
            guard let filter = store.verdictFilter else { return ordered }
            return ordered.filter { $0.verdict == filter }
        }
    }

    /// visibleItems 的 id（焦点、选中、翻页都按它）。
    private var visibleIDs: [String] {
        memo.value("visibleIDs", key: viewKey) { visibleItems.map(\.id) }
    }

    /// 每场一行的数据（只有多张的场；单张见 singleItems）。分组本身在 store 的 Derived 里算好
    /// （takeRows），这里只做筛选：以前这是个计算属性，每次按键都对全部照片 Dictionary(grouping:) + 排序。
    private var groupedItems: [TakeGroup] {
        memo.value("grouped", key: viewKey) { computeGroupedItems() }
    }

    private func computeGroupedItems() -> [TakeGroup] {
        // store 的这几样在循环外取一次：循环里每一场都读 @Published（筛选、客户选中、isPendingTake 里的 overrides）要过一遍
        // 包装和类型转换，7980 张时占整页 groupLayout 的四分之一（优化分析 2026-11-18 PI-03）。行为不变。
        let items = store.items
        let chapter = store.activeChapterFilter
        let overrides = store.overrides
        let verdictFilter = store.verdictFilter
        let clientPickFilter = store.clientPickFilter
        let clientPicks = store.clientPicks
        return store.takeRows.compactMap { row in
            guard row.indices.count >= 2 else { return nil }
            // 「只看这一章」：一场不会跨章，看第一张就够。
            if let chapter, let first = row.indices.first, first < items.count,
               BatchStore.timelineChapter(of: items[first]) != chapter { return nil }
            // 下标是上次 rebuildDerived 时的；items 换掉但还没重算的那一帧，靠这个
            // 守卫别把照片画进错的场（和 item(withID:) 里那道守卫同一套约定）。
            var members = row.indices.compactMap { idx -> BatchItem? in
                guard idx < items.count, items[idx].take == row.take else { return nil }
                return items[idx]
            }
            let alive = members.filter { $0.verdict != .reject }
            let pending = BatchStore.isPendingTake(alive: alive, overrides: overrides)
            if pendingTakesOnly, !pending { return nil }
            // 「场内按评分」先按整场排（BatchStore.scoreOrder：锐度门在整场没淘汰的里比，和 #1 #2 #3、连拍挑选同一个先后），
            // 下面的筛选只拿掉照片、不打乱先后 —— 只拿筛剩的几张排，参照少了会和 #1 #2 #3 排得不一样。
            if takeSortByScore { members = BatchStore.scoreOrder(members) }
            if let filter = verdictFilter {
                members = members.filter { $0.verdict == filter }
            } else if !pending, !alive.isEmpty, !expandedTakes.contains(row.take), !clientPickFilter {
                // 定完的场叠起来：只剩留下的那几张（整场全废的不叠，不然这一行什么都看不见）。
                // 「只看客户选中」时不叠：客户选中的废片也得看得见。
                members = takeSortByScore ? members.filter { $0.verdict != .reject } : alive
            }
            if clientPickFilter { members = members.filter { clientPicks.contains($0.id) } }
            guard !members.isEmpty else { return nil }
            return TakeGroup(group: row.take, members: members)
        }
    }

    /// 分组模式里的单张照片（这一场只有它一张），按拍摄顺序。「只看待处理」时不显示。
    private var singleItems: [BatchItem] {
        memo.value("singles", key: viewKey) { computeSingleItems() }
    }

    private func computeSingleItems() -> [BatchItem] {
        guard !pendingTakesOnly else { return [] }
        // 和 computeGroupedItems 一样：store 的几样循环外取一次（PI-03）。
        let items = store.items
        let verdictFilter = store.verdictFilter
        let clientPickFilter = store.clientPickFilter
        let clientPicks = store.clientPicks
        let chapter = store.activeChapterFilter
        return store.takeRows.compactMap { row -> BatchItem? in
            guard row.indices.count == 1, let idx = row.indices.first, idx < items.count,
                  items[idx].take == row.take else { return nil }
            let item = items[idx]
            if let filter = verdictFilter, item.verdict != filter { return nil }
            if clientPickFilter, !clientPicks.contains(item.id) { return nil }
            if let chapter, BatchStore.timelineChapter(of: item) != chapter { return nil }
            return item
        }
    }

    /// 选中的照片牵扯到的**多张**场的全部成员 —— 「保留选中·其余废片」的候选集。
    /// 支持一次跨多场：每场挑一张，一次性把 5 场的重复全部定案。
    /// 单张场要排除掉：选 4 张毫不相干的照片 + 1 张连拍，候选集里混进那 4 张单张，
    /// 一点定案就把它们一起写成精选了 —— 用户根本没要求改它们的判决。
    /// 按选中记住（store 一发布就作废，GridMemo）：多选着的时候批量栏每次 body 都要它，以前每次对全部照片扫两遍（复制选中的
    /// BatchItem、再整场 filter 一遍）—— 选着照片按方向键、改判，每下都付（优化分析 2026-11-18 PI-06）。现在只碰选中那几张
    /// 和它们那几场（store 的 takeRows），结果的先后照旧是 items 的顺序。
    private var selectionGroupMembers: [String] {
        memo.value("selectionGroup", key: selectedIDs) { computeSelectionGroupMembers() }
    }

    private func computeSelectionGroupMembers() -> [String] {
        let sizes = store.takeSizes
        var takes = Set<Int>()
        for id in selectedIDs {
            if let item = store.item(withID: id), (sizes[item.take] ?? 1) > 1 { takes.insert(item.take) }
        }
        guard !takes.isEmpty else { return [] }
        let items = store.items
        var indices: [Int] = []
        for row in store.takeRows where takes.contains(row.take) {
            for idx in row.indices {
                // 下标是上次 rebuildDerived 的：items 换了还没重算的那一帧，老老实实整场扫（和 members(ofTake:) 一样）。
                guard idx < items.count, items[idx].take == row.take else {
                    return items.filter { takes.contains($0.take) }.map(\.id)
                }
                indices.append(idx)
            }
        }
        return indices.sorted().map { items[$0].id }
    }

    // MARK: - Left: results grid (dark canvas — photos judge better on neutral gray)

    private var gridArea: some View {
        ScrollViewReader { proxy in
            let _ = BatchPerf.body("网格")
            VStack(spacing: 0) {
                if !store.chapterSegments.isEmpty {
                    ChapterTimeline(segments: store.chapterSegments, viewport: viewport,
                                    showPending: gridMode == .byGroup,
                                    minKeepers: store.minKeepersPerChapter,
                                    filtered: store.activeChapterFilter,
                                    onFilter: { chapter in setChapterFilter(chapter, proxy: proxy) }) { segment in
                        jumpToChapter(segment, proxy: proxy)
                    }
                    .equatable()
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 2)
                    // 悬停卡片画在时间轴下面、压在网格上：时间轴得排在网格之上。
                    .zIndex(1)
                    if let chapter = store.activeChapterFilter,
                       let segment = store.chapterSegments.first(where: { $0.chapter == chapter }) {
                        chapterFilterBar(segment, proxy: proxy)
                    }
                }
                ScrollView {
                // pinnedViews：滚到废片区中间也看得见"在哪个区、多少张、理由 chip"。
                // 行距 8：按判决时每一行照片直接是这个 LazyVStack 的孩子（scrollTo 找得到没铺出来的行），分区之间的空在标题上。
                LazyVStack(alignment: .leading, spacing: 8, pinnedViews: [.sectionHeaders]) {
                    if store.items.isEmpty {
                        emptyState
                    } else if gridMode == .byGroup {
                        groupGrid
                    } else {
                        ForEach(Verdict.allCases.reversed(), id: \.self) { verdict in
                            if store.verdictFilter == nil || store.verdictFilter == verdict {
                                verdictSection(verdict, color: verdict.color)
                            }
                        }
                    }
                    // 有照片、但现在的筛选下一张都没有：说清楚是哪个筛选，给一个「显示全部」（U3）。以前整块空白，一句话没有。
                    if let filters = emptyFilterNames {
                        filterEmptyState(filters)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                // 量滚动区里面的宽度（经典滚动条占掉的那 15pt 不算）：每一行按它正好排满。
                .background(GeometryReader { geo in
                    Color.clear.onChange(of: geo.size.width, initial: true) {
                        gridWidth = geo.size.width
                    }
                })
                }
                // 按住一张拖出去（GP-07）：垫在底下、点击穿过去，只在真的拖起来时开 AppKit 的拖放会话（GridDragOut.swift）。
                .background(GridDragOutAnchor(files: { id in dragFiles(id) }))
            }
            .background(AppPalette.canvas)
            // 预览图被清掉的场次（掉出最近 15 场、或者「移除历史记录」里移除过）：整屏灰格子，在格子区正中说一句、给「重新分析」
            // （U6；以前只有状态栏一行红字）。分析在跑就不挡着了。
            .overlay {
                if previewsMissing, !store.isRunning { prunedPreviewsCard }
            }
            // 从审片/连拍挑选回来，网格是重新建的，滚动位置归零 —— 滚回焦点那张。
            // 异步一拍：嵌套的 Lazy 网格要先铺出来 scrollTo 才找得到。
            // AI 在别的 tab 时要定位的照片（cull_show_photos 的 pending）也在这里补上。
            .onAppear {
                applyViewRequest(proxy)
                // 整场的宽高比后台先读（PI-05）：以前不在屏的分区（按判决时的可用、废片）要等第一次按方向键（↑ ↓ 的行表、滚动定位
                // 要整页的分行）才在主线程上当场读，几百张的场次第一下卡 35–60 ms、上千张约 0.1–0.25 秒。都读过了就什么都不做。
                warmAspects()
                guard let id = focusedID else { return }
                DispatchQueue.main.async { scrollGrid(proxy, id, anchor: .center) }
            }
            .onChange(of: store.viewRequest) { applyViewRequest(proxy) }
            // 大场次第一次打开：先全按 2:3 排，后台读完比例整屏重排一次 —— 重排以后把焦点那张滚回眼前（R7）。
            .onChange(of: aspectEpoch) {
                guard let id = focusedID else { return }
                DispatchQueue.main.async { scrollGrid(proxy, id, anchor: .center) }
            }
            // 分析 / 导出这类任务跑完：读不出比例的预览可能补回来了（重新分析），再给一次机会。
            .onChange(of: store.isRunning) { _, running in
                if !running, PhotoAspect.retryFailed() { aspectEpoch += 1 }
            }
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(.leftArrow) { moveFocus(-1, proxy: proxy); return .handled }
            .onKeyPress(.rightArrow) { moveFocus(1, proxy: proxy); return .handled }
            .onKeyPress(.upArrow) { moveFocusVertically(-1, proxy: proxy); return .handled }
            .onKeyPress(.downArrow) { moveFocusVertically(1, proxy: proxy); return .handled }
            .onKeyPress(.space) { openFocused(); return .handled }
            .onKeyPress(characters: .init(charactersIn: "dD")) { press in
                guard press.modifiers.isSubset(of: [.shift, .capsLock]) else { return .ignored }
                jumpToNextPendingTake(proxy)
                return .handled
            }
            // C：进连拍挑选。⌘C（拷贝）之类放过去。
            .onKeyPress(characters: .init(charactersIn: "cC")) { press in
                guard press.modifiers.isSubset(of: [.shift, .capsLock]) else { return .ignored }
                return pickFromKeyboard() ? .handled : .ignored
            }
            .onKeyPress(.return) { openFocused(); return .handled }
            // ?：快捷键一览。
            .onKeyPress(characters: .init(charactersIn: "?")) { _ in
                showShortcuts.toggle()
                return .handled
            }
            // [ ]：上一章 / 下一章（时间轴上那一段的第一张）。
            .onKeyPress(characters: .init(charactersIn: "[]")) { press in
                guard press.modifiers.isDisjoint(with: [.command, .option, .control]) else { return .ignored }
                jumpChapter(press.characters == "]" ? 1 : -1, proxy: proxy)
                return .handled
            }
            // 只认按下：现在改判后焦点会挪到下一张，按住 3 的按键重复会一张接一张往下废。
            .onKeyPress(characters: .init(charactersIn: "1230"), phases: .down) { press in
                applyDigit(press.characters, proxy: proxy) ? .handled : .ignored
            }
            // - / =：缩略图小一号 / 大一号（Lightroom 网格的习惯）。
            .onKeyPress(characters: .init(charactersIn: "-=+")) { press in
                guard press.modifiers.isDisjoint(with: [.command, .option, .control]) else { return .ignored }
                let step: Double = press.characters == "-" ? -20 : 20
                withAnimation(AppMotion.animation(.easeOut(duration: 0.15))) { thumbSize = min(260, max(90, thumbSize + step)) }
                if let id = focusedID { DispatchQueue.main.async { scrollGrid(proxy, id, anchor: .center) } }
                return .handled
            }
            .overlay(alignment: .bottom) { gridToastView }
            // 只给 --batch-ui --perf grid：量刷新时的按键从这里进来，走和上面真按键同一段代码。界面运行时从不发。
            .onReceive(BatchPerf.keys) { key in
                switch key {
                case "→": moveFocus(1, proxy: proxy)
                case "←": moveFocus(-1, proxy: proxy)
                case "↓": moveFocusVertically(1, proxy: proxy)
                case "↑": moveFocusVertically(-1, proxy: proxy)
                // --perf sel：选中网格里头 N 张（离屏点不出 ⌘ 多选）。
                case let k where k.hasPrefix("select:"):
                    selectedIDs = Set(visibleIDs.prefix(Int(k.dropFirst(7)) ?? 0))
                default: _ = applyDigit(key, proxy: proxy)
                }
                SnapshotPreview.gridFocus = focusedID
            }
        }
    }

    /// 数字键 1 / 2 / 3 / 0：精选 / 可用 / 废片 / 恢复自动。返回 false = 没有可改的（没焦点也没选中），按键放过去。
    private func applyDigit(_ characters: String, proxy: ScrollViewProxy) -> Bool {
        // A digit hits the ⌘/⇧ selection when there is one —
        // "select five, press 3" used to reject only the focused photo.
        // 只改选中里还看得见的，改完清掉选中（和批量栏一样）：以前不清，接着用方向键走到别的照片
        // 再按数字，改的还是早先那几张（GridSelectionRules.swift）。
        let before = visibleIDs
        let pick = GridSelectionRules.digitTargets(selected: selectedIDs, visible: before, focused: focusedID)
        if pick.clearSelection { selectedIDs.removeAll() }
        guard !pick.ids.isEmpty else { return false }
        let verdict: Verdict?
        switch characters {
        case "1": verdict = .pick
        case "2": verdict = .usable
        case "3": verdict = .reject
        default: verdict = nil
        }
        // 改判动画（PI-01）：格子、行不再挪位动画，只有被改那一格的判决色过渡（AppMotion.reflow 一行改回去）。
        withAnimation(AppMotion.reverdict) {
            store.setOverrideBatch(pick.ids, verdict)
        }
        // 改的是选中的几张也要管焦点：焦点那张也在选中里（⇧点、⌘A、点场标题）、被筛掉或整场叠掉时
        // 以前焦点不动，留在看不见的照片上。
        keepPlace(changed: pick.ids, before: before, proxy: proxy)
        if pick.fromSelection, let text = GridSelectionRules.changedNotice(count: pick.ids.count, verdict: verdict) {
            showGridToast(text, verdict: verdict)
        }
        return true
    }

    // MARK: 网格多选：数字键改了多张的提示、筛选变了剪选中（规则见 GridSelectionRules.swift）

    /// 数字键一次改了多张时，网格底部闪一下「已改 N 张 → 废片」（和审片的提示同一个样子）。
    @State private var gridToast: (text: String, symbol: String, color: Color, token: Int)?

    @ViewBuilder
    private var gridToastView: some View {
        if let toast = gridToast {
            Label(toast.text, systemImage: toast.symbol)
                .font(.callout.bold())
                .padding(.horizontal, 14).padding(.vertical, 7)
                // 字是界面的判决色（相纸压深过）：底跟主题（深色照旧黑 0.7，浅色是卡片色，TA-08）。
                .background(AppPalette.toastFill, in: Capsule())
                .overlay(Capsule().stroke(toast.color.opacity(0.8), lineWidth: 1.5))
                .foregroundStyle(toast.color)
                .padding(.bottom, 16)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }

    private func showGridToast(_ text: String, verdict: Verdict?) {
        let token = (gridToast?.token ?? 0) + 1
        let symbol: String = verdict?.symbol ?? "arrow.uturn.backward"
        let color: Color = verdict?.color ?? AppPalette.ink
        withAnimation(.easeOut(duration: 0.12)) { gridToast = (text, symbol, color, token) }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1600))
            guard gridToast?.token == token else { return }
            withAnimation(.easeIn(duration: 0.25)) { gridToast = nil }
        }
    }

    /// 决定网格里看得见哪些照片的状态：判决筛选、客户选中、理由 chip、临界、章节（含 [ ] 和时间轴换章）、
    /// 按判决 / 按分组、只看待处理、单张区展开、场的展开收起。
    private var selectionScope: GridSelectionScope {
        GridSelectionScope(verdictFilter: store.verdictFilter, clientPickFilter: store.clientPickFilter,
                           reasonFilter: store.reasonFilter, borderlineFilter: store.borderlineFilter,
                           chapterFilter: store.activeChapterFilter, gridMode: gridMode,
                           pendingTakesOnly: pendingTakesOnly, showSingles: showSingles, expandedTakes: expandedTakes)
    }

    /// 看不见了的选中剪掉：留着的话顶栏还写「已选 N 张」，数字键、批量栏、拼图都会改到看不见的照片。
    private func pruneSelectionToVisible() {
        guard !selectedIDs.isEmpty else { return }
        let kept = GridSelectionRules.pruned(selectedIDs, visible: visibleIDs)
        if kept != selectedIDs { selectedIDs = kept }
    }

    /// Freeze the current grid order, then open — see `pagingOrder`.
    /// 分组模式下 visibleItems 是每场展开后的全部成员（以前只有封面：打开一场
    /// 10 张按 → 会跳到下一场，审片也只审封面、18 张静默跳过 13 张）。
    private func openInspector(_ id: String) {
        pagingOrder = visibleIDs
        inspectedID = id
    }

    private func enterReview() {
        pagingOrder = reviewOrder()
        reviewSkippable = pagingOrder.contains { store.item(withID: $0).map { $0.verdict != .reject } ?? false }
        reviewMode = true
    }

    /// 审片的顺序。按判决模式 = 网格上看到的（分区 + 筛选）。分组模式不能照抄网格：那里单张收着、
    /// 「只看待处理」还会把定完的场藏掉 —— 连拍挑完按 F，审的要么是空的、要么漏掉全部单张（审查发现）。
    /// 分组模式就按拍摄时间过整场（判决筛选、只看这一章照样生效）。
    private func reviewOrder() -> [String] {
        guard gridMode == .byGroup else { return visibleIDs }
        let items = store.items
        let chapter = store.activeChapterFilter
        let ids = store.takeRows.flatMap { row in
            row.indices.compactMap { idx -> String? in
                guard idx < items.count, items[idx].take == row.take else { return nil }
                let item = items[idx]
                if let filter = store.verdictFilter, item.verdict != filter { return nil }
                if store.clientPickFilter, !store.clientPicks.contains(item.id) { return nil }
                if let chapter, BatchStore.timelineChapter(of: item) != chapter { return nil }
                return item.id
            }
        }
        return ids.isEmpty ? visibleIDs : ids
    }

    /// 进连拍挑选，从这一场开始。focus = 键盘高亮先落在哪张。
    private func pickTake(_ take: Int, focus: String?) {
        guard (store.takeSizes[take] ?? 0) >= 2 else { return }
        pickRequest = .take(take, focus: focus, chapter: store.activeChapterFilter)
    }

    /// 当前范围里有几个多张的场（「只看这一章」开着就只数这一章）—— 本章根本没连拍时别说「挑完了」。
    private var burstTakesInScope: Int {
        guard let chapter = store.activeChapterFilter else { return store.takeStats.takes }
        let items = store.items
        return store.takeRows.reduce(0) { n, row in
            guard row.indices.count >= 2, let first = row.indices.first, first < items.count,
                  BatchStore.timelineChapter(of: items[first]) == chapter else { return n }
            return n + 1
        }
    }

    /// 当前范围里还待处理的场数：「只看这一章」开着就是这一章的（时间轴上那段记着），否则全部。
    private var pendingInScope: Int {
        guard let chapter = store.activeChapterFilter else { return store.pendingTakeCount }
        return store.chapterSegments.first { $0.chapter == chapter }?.pendingTakes ?? 0
    }

    /// 网格焦点正好在这一场里就返回它（进挑选时高亮先落在它上面）。
    private func focus(in members: [BatchItem]) -> String? {
        guard let id = focusedID, members.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    /// ⌘多选的几张：都在同一场就按整场挑（选中的预先留、其余废），跨场就只挑这几张。
    private func pickSelection() {
        let ids = store.items.filter { selectedIDs.contains($0.id) }.map(\.id)
        if let request = PickRequest.forSelection(ids, store: store) {
            pickRequest = request
        }
    }

    /// 「开始挑选」：焦点所在的场还待处理就从它开始，否则从它后面第一个待处理场开始（到底绕回）。
    private func startPicking() {
        var pending = store.pendingTakes
        let chapter = store.activeChapterFilter
        if let chapter {
            pending = pending.filter { store.members(ofTake: $0).first.map(BatchStore.timelineChapter(of:)) == chapter }
        }
        guard !pending.isEmpty else { return }
        let current = focusedID.flatMap { store.item(withID: $0)?.take } ?? lastVisitedTake ?? -1
        let take = pending.first { $0 >= current } ?? pending[0]
        pickRequest = .take(take, focus: focusedID, chapter: chapter)
    }

    /// C 键：选了 2 张以上挑选中的；焦点在多张场里就挑这一场；都不是就从待处理的开始挑。
    private func pickFromKeyboard() -> Bool {
        if selectedIDs.count >= 2 {
            pickSelection()
            return true
        }
        if let id = focusedID, let item = store.item(withID: id), (store.takeSizes[item.take] ?? 0) >= 2 {
            pickTake(item.take, focus: id)
            return true
        }
        guard pendingInScope > 0 else { return false }
        startPicking()
        return true
    }

    /// Finder-style selection. Plain click focuses one photo and drops any
    /// selection; ⌘ toggles; ⇧ selects the run between the focused photo and
    /// this one in grid order. (Before: once anything was ⌘-selected, EVERY
    /// plain click toggled, and there was no range select at all.)
    private func handleClick(ids: [String], anchorID: String) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift), let anchor = focusedID {
            let order = visibleIDs
            if let a = order.firstIndex(of: anchor), let b = order.firstIndex(of: anchorID) {
                selectedIDs.formUnion(order[min(a, b)...max(a, b)])
                return
            }
        }
        if flags.contains(.command) {
            if ids.allSatisfy({ selectedIDs.contains($0) }) {
                ids.forEach { selectedIDs.remove($0) }
            } else {
                ids.forEach { selectedIDs.insert($0) }
            }
            return
        }
        selectedIDs.removeAll()
        focusedID = anchorID
    }

    // MARK: 按比例排满一行（算法见 JustifiedRows.swift）

    /// 网格里的一行照片。
    private struct GridRow: Identifiable {
        /// 「分区-第几行」：scrollTo 的目标（一行照片是 Lazy 栈的直接孩子，没铺出来也找得到）。
        let id: String
        let items: ArraySlice<BatchItem>
        let widths: [CGFloat]
        let height: CGFloat
    }

    /// 一行能用的宽度。
    private var rowWidth: CGFloat {
        var width = gridWidth - 28  // LazyVStack padding 14 × 2
        if gridMode == .byGroup { width -= 2 * TakeShelves.pad }  // 每场那个小组自己的 pad
        return max(120, width)
    }

    /// 想要的行高：滑杆的数乘 1.2（以前滑杆是方格的边长，竖片在里面只有三分之二宽；现在同一档照片大一圈）。
    private var rowTarget: CGFloat { thumbSize * 1.2 }

    /// 分行结果的键：行宽、目标行高、比例的版本。读 aspectEpoch：后台读完比例以后 body 跟着重算。
    private var layoutKey: GridLayoutCache.Key {
        GridLayoutCache.Key(width: rowWidth, target: rowTarget, epoch: aspectEpoch, generation: PhotoAspect.generation)
    }

    /// 这几张的分行（缓存：id 序列、行宽、行高、比例版本都没变就是上次那份，GridLayoutCache）。
    private func layout(_ items: [BatchItem], ids: [String]? = nil, prefix: String) -> GridLayoutCache.Section {
        memo.layout.section(prefix: prefix, ids: ids ?? items.map(\.id), key: layoutKey) { aspects(items) }
    }

    /// 这几张的宽高比（一把锁批量取）。没读过文件头的不超过 600 张就当场读（约 0.1 ms 一张）；更多（几千张的场次第一次打开）
    /// 先按竖拍 2:3 排，后台把整场读完再排一次 —— 不在主线程上卡半秒。读不出来的（预览被清了）记过「试过」，不算没读过：
    /// 不会每次重算再读一遍，也不会后台读完 → 重排 → 再读地空转（R1 / R2）。
    private func aspects(_ items: [BatchItem]) -> [CGFloat] {
        let paths = items.map(\.previewPath)
        let found = PhotoAspect.lookup(paths: paths)
        if found.untried.isEmpty { return found.aspects.map { $0 ?? PhotoAspect.fallback } }
        if found.untried.count <= 600 { return PhotoAspect.resolve(paths: paths) }
        DispatchQueue.main.async { warmAspects() }
        return found.aspects.map { $0 ?? PhotoAspect.fallback }
    }

    /// 后台把整场的文件头读完。只有真学到了新比例才加 aspectEpoch（重排一次）：全读不出来时再排一次也是原样。
    private func warmAspects() {
        guard !memo.warming else {
            // 正在读的可能是上一场的：读完以后再看一眼现在这一场。
            memo.warmAgain = true
            return
        }
        let paths = store.items.map(\.previewPath)
        guard !PhotoAspect.lookup(paths: paths).untried.isEmpty else { return }
        memo.warming = true
        Task.detached(priority: .userInitiated) {
            let learned = PhotoAspect.warm(paths: paths)
            await MainActor.run {
                memo.warming = false
                let again = memo.warmAgain
                memo.warmAgain = false
                if learned > 0 || again { aspectEpoch += 1 }
            }
        }
    }

    private func gridRows(_ items: [BatchItem], ids: [String]? = nil, prefix: String) -> [GridRow] {
        let section = layout(items, ids: ids, prefix: prefix)
        return section.rows.indices.map { index in
            let row = section.rows[index]
            return GridRow(id: section.rowIDs[index], items: items[row.range], widths: row.widths, height: row.height)
        }
    }

    /// 一行照片。`cell` 给每张建格子（宽、高从这一行来）。
    private func rowView<Cell: View>(_ row: GridRow, @ViewBuilder cell: @escaping (BatchItem, CGFloat, CGFloat) -> Cell) -> some View {
        HStack(alignment: .top, spacing: JustifiedRows.spacing) {
            ForEach(Array(zip(row.items, row.widths)), id: \.0.id) { item, width in
                cell(item, width, row.height).id(item.id)
            }
        }
        .id(row.id)
    }

    /// 网格里现在的全部行，按屏幕上从上到下的顺序（↑ ↓ 和滚动定位用）：按判决 = 三个分区接起来，按分组 = 每场的行、
    /// 最后是展开着的单张区。和 body 用同一份分行缓存，自己也记着（store、视图选项、分行的键都没变就是上次那份）。
    private func navigationRows() -> [GridMemo.NavRow] {
        memo.value("navRows", key: GridMemo.NavKey(view: viewKey, layout: layoutKey)) {
            var out: [GridMemo.NavRow] = []
            func add(_ items: [BatchItem], ids: [String]? = nil, prefix: String) {
                let section = layout(items, ids: ids, prefix: prefix)
                for (index, cells) in section.cells.enumerated() {
                    out.append(GridMemo.NavRow(id: section.rowIDs[index], cells: cells))
                }
            }
            if gridMode == .byGroup {
                out = groupNavRows
                if showSingles { add(singleItems, prefix: "singles") }
            } else {
                for verdict in Verdict.allCases.reversed() where store.verdictFilter == nil || store.verdictFilter == verdict {
                    add(sectionItems(verdict), ids: sectionIDs(verdict), prefix: verdict.rawValue)
                }
            }
            return out
        }
    }

    /// ↑ ↓ 用：每一行的格子。
    private func navigationCells() -> [[JustifiedRows.Cell]] {
        memo.value("navCells", key: GridMemo.NavKey(view: viewKey, layout: layoutKey)) { navigationRows().map(\.cells) }
    }

    /// 滚到这张照片。按判决时滚到它所在的那一行（行是 Lazy 栈的直接孩子，没铺出来也找得到）。按分组时行在每场自己的栈里：
    /// 这一格已经铺出来了就直接找它；没铺出来（跳到很远的一场）先滚到那一场，下一拍再对准这一格。
    private func scrollGrid(_ proxy: ScrollViewProxy, _ id: String, anchor: UnitPoint?) {
        if gridMode == .byVerdict {
            if let row = navigationRows().first(where: { $0.cells.contains { $0.id == id } }) {
                proxy.scrollTo(row.id, anchor: anchor)
            }
            return
        }
        if viewport.isMounted(id) {
            proxy.scrollTo(id, anchor: anchor)
            return
        }
        guard let target = groupScrollTarget(id) else { return }
        proxy.scrollTo(target, anchor: anchor ?? .center)
        DispatchQueue.main.async { proxy.scrollTo(id, anchor: anchor ?? .center) }
    }

    /// 按分组时，这张没铺出来：先滚到哪个 Lazy 栈的直接孩子。在某一场里 = 那一场所在的那一块（独占一块的场、或者并排的
    /// 那一行，groupLayout.anchors）；在展开的单张区里 = 它所在的那一行
    /// （以前滚到整个单张区的中点，几百张单张时离目标很远）；网格里没有它（定完的场里叠起来的废片、被筛掉的）= 它那一场
    /// 还在网格里就滚到那一场，不在就不滚（以前一律滚到最底下的「单张」，R8）。
    private func groupScrollTarget(_ id: String) -> String? {
        let anchors = groupLayout.anchors
        if let inTake = groupedItems.first(where: { $0.members.contains { $0.id == id } }) {
            // 拆开的大场：滚到它所在的那一行（整场一块时滚到这一场，这一场一铺出来里面每一格都在；拆开以后只铺眼前几行）。
            return partTarget(groupLayout, take: inTake.group, id: id) ?? anchors[inTake.group]
        }
        if showSingles, let row = navigationRows().last(where: { $0.cells.contains { $0.id == id } }),
           row.id.hasPrefix("singles-") {
            return row.id
        }
        guard let take = store.item(withID: id)?.take else { return nil }
        return anchors[take]
    }

    /// 有照片、但现在的筛选下网格里一张都没有：是哪几个筛选（nil = 不是这种情况）。按分组时单张区收着不算空
    /// （「单张 N」那一行还在）。
    private var emptyFilterNames: [String]? {
        guard !store.items.isEmpty else { return nil }
        let byGroup = gridMode == .byGroup
        if byGroup {
            guard groupedItems.isEmpty, singleItems.isEmpty else { return nil }
        } else {
            guard visibleItems.isEmpty else { return nil }
        }
        var names: [String] = []
        if let segment = store.activeChapterFilter.flatMap({ c in store.chapterSegments.first { $0.chapter == c } }) {
            names.append(segment.undated ? "无拍摄时间的照片" : "章节 \(segment.chapter + 1)")
        }
        if store.clientPickFilter { names.append("客户选中") }
        if let verdict = store.verdictFilter { names.append(verdict.rawValue) }
        if byGroup {
            if pendingTakesOnly { names.append("只看待处理") }
        } else {
            if store.borderlineFilter { names.append("只看临界照片") }
            // 理由筛选只管废片区：别的区本来就没有照片时才轮到它。
            if let reason = store.reasonFilter, store.verdictFilter == nil || store.verdictFilter == .reject {
                names.append("理由「\(BatchStore.reasonLabel(reason))」")
            }
        }
        return names.isEmpty ? nil : names
    }

    private func filterEmptyState(_ filters: [String]) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 34))
                .foregroundStyle(AppPalette.tertiary)
            Text("「" + filters.joined(separator: "」+「") + "」下没有照片")
                .foregroundStyle(AppPalette.secondary)
            Text("这一场共 \(store.items.count) 张，都被" + (filters.count > 1 ? "这几个" : "这个") + "筛选条件挡在外面了")
                .font(.caption).foregroundStyle(AppPalette.secondary)
            Button("显示全部") { clearGridFilters() }
                .buttonStyle(.accentProminent)
                .help("关掉判决筛选、只看客户选中、只看这一章、只看临界、理由筛选和只看待处理")
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 90)
        .padding(.bottom, 40)
    }

    /// 「显示全部」：把会让网格变空的筛选全关掉（视图方式、排序、单张区展开不动）。
    private func clearGridFilters() {
        store.verdictFilter = nil
        store.clientPickFilter = false
        store.reasonFilter = nil
        store.borderlineFilter = false
        store.chapterFilter = nil
        pendingTakesOnly = false
    }

    /// 这一场的预览图被清掉了（判决还在）：预览文件夹没了、第一张的预览也读不到。和 store 里那句状态栏提示同一个判断；
    /// 按 store 变没变记着，不是每次重绘都去看磁盘。
    private var previewsMissing: Bool {
        memo.value("previewsMissing") {
            guard let first = store.items.first else { return false }
            let fm = FileManager.default
            return !fm.fileExists(atPath: store.sessionDir.appendingPathComponent("previews").path)
                && !fm.fileExists(atPath: first.previewPath)
        }
    }

    private var prunedPreviewsCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "photo.badge.arrow.down")
                .font(.system(size: 30))
                .foregroundStyle(AppPalette.secondary)
            Text("这一场的预览图清掉了")
                .font(.headline)
            Text("为了省空间（掉出了最近 15 场，或者从「移除历史记录」里移除过）。判决和人工改判都还在。")
                .font(.callout).foregroundStyle(AppPalette.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("重新分析") { store.runAnalysis() }
                .buttonStyle(.accentProminent)
                .controlSize(.large)
                .disabled(store.photoDir == nil)
            Text("没变的照片只重做预览，人工改判不会动")
                .hintText()
        }
        .padding(22)
        .frame(maxWidth: 380)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppPalette.ink.opacity(0.10), lineWidth: 1))
        // 先合成一层再投影（同时间轴悬停卡片）：不然卡片里的图标、每行字各投一次，相纸下字周围一圈灰晕。
        .compositingGroup()
        .shadow(color: .black.opacity(0.45), radius: 18, y: 6)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.stack")
                .font(.system(size: 42))
                .foregroundStyle(AppPalette.tertiary)
            if store.isRunning {
                Text(store.progressText.isEmpty ? "分析中..." : store.progressText)
                    .foregroundStyle(AppPalette.secondary)
            } else if let error = store.lastError {
                // The status-bar error is easy to miss; an empty grid is exactly
                // when the user is staring at the middle of the window.
                Text(error)
                    .foregroundStyle(AppPalette.reject)
                    .frame(maxWidth: 480)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                if Diagnostics.mentionsPrivacySettings(error) { PrivacySettingsButton() }
                Button("重新分析") { store.runAnalysis() }
                    .disabled(store.photoDir == nil)
            } else if let dir = store.photoDir {
                Text("已选择 \(dir.lastPathComponent)，还没有分析结果")
                    .foregroundStyle(AppPalette.secondary)
                Button("开始分析") { store.runAnalysis() }
                    .buttonStyle(.accentProminent)
            } else {
                Text("还没有分析结果")
                    .foregroundStyle(AppPalette.secondary)
                Button("选择照片文件夹...") { pickFolder() }
            }
            // 以前这里是一整行密密麻麻的快捷键；现在有快捷键表了，只留两条最有用的入口。
            // 新用户最需要的这行指路：以前是 .caption + 系统三级灰，2.26:1（UX-12）。hintText = 11pt + 主题的二级字（每套 ≥ 4.5:1，自检核对）。
            Text("也可以把照片文件夹从访达直接拖进窗口 · 插上相机存储卡会问要不要导入 · 按 ? 看全部快捷键")
                .hintText()
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 120)
    }

    /// Keeper-rate by focal length / ISO — which gear and settings actually
    /// produce keepers, a byproduct competitors don't surface.
    private var statsPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("拍摄复盘 (出片率 = 非废片占比)").font(.headline)
            if store.focalStats.isEmpty && store.isoStats.isEmpty {
                Text("没有 EXIF 数据 (需要重新分析一次)").foregroundStyle(AppPalette.secondary)
            }
            if !store.focalStats.isEmpty {
                Text("按焦段").font(.caption).foregroundStyle(AppPalette.secondary)
                ForEach(store.focalStats) { b in
                    HStack {
                        Text(b.label).frame(width: 90, alignment: .leading)
                        ProgressView(value: Double(b.ratePct), total: 100).frame(width: 120)
                        Text("\(b.ratePct)% (\(b.keepers)/\(b.total))").font(.caption).monospacedDigit()
                    }
                }
            }
            if !store.isoStats.isEmpty {
                Text("按 ISO").font(.caption).foregroundStyle(AppPalette.secondary)
                ForEach(store.isoStats) { b in
                    HStack {
                        Text(b.label).frame(width: 90, alignment: .leading)
                        ProgressView(value: Double(b.ratePct), total: 100).frame(width: 120)
                        Text("\(b.ratePct)% (\(b.keepers)/\(b.total))").font(.caption).monospacedDigit()
                    }
                }
            }
            // VLM calibration: pure counting, no learning — a high release rate
            // means the model's rejects aren't trustworthy on this kind of shoot.
            let vlmSuggested = store.items.filter(\.vlmReject)
            if !vlmSuggested.isEmpty {
                Divider()
                Text("本地模型判断校准").font(.caption).foregroundStyle(AppPalette.secondary)
                let released = vlmSuggested.filter { $0.verdict != .reject }.count
                Text("本地模型建议淘汰 \(vlmSuggested.count) 张 · 你放行了其中 \(released) 张 (\(released * 100 / vlmSuggested.count)%)")
                    .font(.caption)
                    .foregroundStyle(released * 2 > vlmSuggested.count ? AppPalette.warning : .primary)
            }
            // 从你的改判反推滑杆：你放行了哪些被这条线判死的，线就该退到哪。
            // 不是机器学习，是算术 —— 但它是"学习你的风格"里诚实能做的那部分。
            if !store.thresholdSuggestions.isEmpty || store.manualRejectsWithoutReason > 0 {
                Divider()
                Text("阈值建议（从你的改判反推）").font(.caption).foregroundStyle(AppPalette.secondary)
                ForEach(store.thresholdSuggestions) { sug in
                    HStack(spacing: 6) {
                        Text("你放行了 \(sug.released) 张被「\(sug.kind.rawValue)」判死的 → 建议 \(sug.currentText) → \(sug.suggestedText)（能救回 \(sug.rescued)/\(sug.released)）")
                            .font(.caption)
                        Button("应用") { store.applySuggestion(sug) }
                            .controlSize(.small)
                    }
                }
                if store.thresholdSuggestions.contains(where: { $0.kind == .faceQuality }) {
                    Text("人脸质量那条是近似值：小脸按景别自动放宽，连拍组内走相对比较，同一个数对不同照片不是同一条线")
                        .hintText()
                }
                if store.manualRejectsWithoutReason > 0 {
                    Text("你手动废掉了 \(store.manualRejectsWithoutReason) 张滑杆一个理由都没给的 —— 滑杆漏掉的，没有信号说明该收紧哪条线")
                        .font(.caption).foregroundStyle(AppPalette.secondary)
                }
            }
            let rescued = store.items.filter { !$0.vlmRescued.isEmpty }.count
            if rescued > 0 {
                Text("复审平反 \(rescued) 张 (算法误杀被本地模型纠正)")
                    .font(.caption).foregroundStyle(AppPalette.pick)
            }
        }
        .padding()
        .frame(minWidth: 320)
    }

    /// 「接受推荐」确认框的标题 / 说明，数是按下按钮那一刻算好的（`acceptPreview`）—— 以前每次重绘都
    /// 重新扫一遍全场。单独成属性：三元 + 插值拼在视图构建器里，Xcode 16 类型检查会超时（同 takeStatusText）。
    private var acceptTitle: String {
        let scope = acceptScope != nil ? "把本章 " : "把 "
        return scope + "\(acceptPreview.takes) 场按推荐定案？"
    }

    /// 状态栏「XMP 待更新」的字：同名共用一个 .xmp 写不了的单独说（点了也写不了，点开是点名的提示）。
    private var xmpStaleLabel: String {
        let n = store.xmpStaleCount
        let shared = store.xmpSharedSidecarCount
        if shared > 0 && shared >= n { return "XMP：\(shared) 张同名共用一个 .xmp，没写 · 点这里看是哪几张" }
        if shared > 0 { return "XMP 待更新 \(n) 张（\(shared) 张同名冲突写不了）· 点这里重新写入" }
        return "XMP 待更新 \(n) 张 · 点这里重新写入"
    }

    /// 状态栏「XMP 待更新」的说明。单独成属性：插值拼在视图构建器里，Xcode 16 类型检查会超时（同 acceptTitle）。
    private var xmpStaleHelp: String {
        let n = store.xmpStaleCount
        return "有 \(n) 张的判决、星级或客户选中和上次写进 XMP 的不一样（或者上次没写进去），Lightroom / Capture One 读到的还是旧的。" +
            "点这里只重写这 \(n) 张，其余的一个字节不动（在 LR / C1 里改过星级、这边没动的照片不会被盖回去；别的软件写的 XMP 只改星级/色标，调色等原样保留）。" +
            "sidecar 被删了、被别的软件整份覆盖了，用「导出 › 全部重写 XMP」"
    }

    /// 状态栏「N 张没进网格」的提示：两种原因都说、列前 10 个名字（EC-01）。分开拼：一长串 + 在 CI 的 Xcode 16 上类型检查会慢。
    private var unparsedHelp: String {
        let names = store.unparsedNames
        let n = names.count
        let list = names.prefix(10).joined(separator: "、") + (n > 10 ? " 等" : "")
        let why = "文件夹里有 \(n) 张照片不在网格里：解不开（文件损坏、格式不支持、分析时还在拷贝），或者上次分析取消时还没轮到。"
        return why + "点「重新分析」再试一次（没变的照片直接复用）。" + list
    }

    private var brokenPairHelp: String {
        let names = store.brokenPairNames
        let list = FailureNames.list(names, unit: "张")
        let what = "这 \(names.count) 张的 JPG 坏了（不完整、是空的或打不开），RAW 可用：判决是按 RAW 的画面做的。"
        return what + "卡先别格式化，从卡上重新拷一次。" + list
    }

    private var skippedFoldersHelp: String {
        ImageLoader.SkippedFolder.note(store.skippedFolders) ?? ""
    }

    /// 文件夹菜单里的「废片移到废纸篓」（优化分析 NU5 以前在「导出」菜单最底下）。
    private var trashMenuButton: some View {
        Button(trashMenuTitle, role: .destructive) {
            // 打开确认框之前现取一次拼图在用的（拼图工程先挂到这一场），框上的张数和按下去移的对得上。
            store.refreshCollageInUse()
            showTrashConfirm = true
        }
        // 拼图里在用的默认不移、但确认框里能「连这些一起移」：只有两样都是 0 才灰掉。
        // 存储卡上的一场（审查 S07）也灰掉：确认框那句「系统废纸篓，可随时恢复」在卡上不成立（顶上横幅说为什么）。
        .disabled(store.trashableRejectCount + store.collageProtectedRejectCount == 0 || store.isRunning
                  || store.isCardSession)
    }

    /// 「废片移到废纸篓」菜单项：拼图里在用的默认不移，单独报出来（不悄悄归零）。
    private var trashMenuTitle: String {
        let n = store.trashableRejectCount
        let inCollage = store.collageProtectedRejectCount
        if store.collageInUseUnknown != nil, inCollage > 0 { return "废片移到废纸篓 (拼图工程没读进来，\(inCollage) 张先不移)" }
        return inCollage > 0 ? "废片移到废纸篓 (\(n)，另 \(inCollage) 张在拼图里)" : "废片移到废纸篓 (\(n))"
    }

    /// 「废片移到废纸篓」确认框的标题。
    private var trashTitle: String {
        let n = store.trashableRejectCount
        let inCollage = store.collageProtectedRejectCount
        if store.collageInUseUnknown != nil, inCollage > 0 { return "拼图工程没读进来：说不清哪些废片用在拼图里" }
        if n == 0 && inCollage > 0 { return "废片都用在拼图 / 印样 / 方案里 (\(inCollage) 张)" }
        return "把 \(n) 张废片移到废纸篓？"
    }

    /// 确认框第二个按钮：连拼图里在用的一起移。
    private var trashAlsoCollageTitle: String {
        let total = store.trashableRejectCount + store.collageProtectedRejectCount
        return "连这些一起移 (共 \(total) 张，格子会空)"
    }

    /// 「废片移到废纸篓」确认框的说明：客户选中的废片不动、拼图里在用的默认不动，都要说出来。
    private var trashMessage: String {
        let kept = store.clientPickRejectCount
        let client = kept > 0 ? "客户选中的 \(kept) 张废片不动 (客户点名要的)。" : ""
        let inCollage = store.collageProtectedRejectCount
        var collage = inCollage > 0
            ? "废片里有 \(inCollage) 张用在拼图 / 印样 / 方案里，默认跳过；点「连这些一起移」的话，那些格子、印样帧会空着。"
            : ""
        if let unknown = store.collageInUseUnknown, inCollage > 0 {
            // 工程没读进来（审查跟进）：哪张在用说不清，默认一张都不移
            collage = "这一场的拼图工程没读进来（\(unknown)），说不清哪些废片用在拼图 / 印样 / 方案里，默认一张都不移；" +
                "修好拼图工程后重新打开这一场再移。确定不要了的话点「连这些一起移」，拼图里用到的格子、印样帧会空着。"
        }
        return client + collage + "原图 (RAW+JPG 成对一起) 和 XMP 会移到系统废纸篓，可随时恢复，不是永久删除。"
    }

    private var acceptMessage: String {
        let scope = acceptScope != nil ? "只动这一章。" : ""
        return scope + "每个有精选的待处理场：精选留下，其余可用设为废片。你手动改判过的照片不动。整个操作 ⌘Z 一次撤销。"
    }

    private var groupToolbar: some View {
        let stats = store.takeStats
        let chapter = store.activeChapterFilter
        // 「只看这一章」开着就只算、只动这一章（长场次一章一章过）；否则全场。
        let rec = chapter.map { store.recommendationSummary(inChapter: $0) } ?? store.recommendationSummary
        let bursts = burstTakesInScope
        let decided = max(0, bursts - pendingInScope)
        return HStack(spacing: 10) {
            if pendingInScope > 0 {
                Button { startPicking() } label: {
                    Label("开始挑选 · " + (store.activeChapterFilter != nil ? "本章" : "") + "待处理 \(pendingInScope) 场",
                          systemImage: "rectangle.stack")
                }
                .controlSize(.small)
                .help("一组一组过 (C)：整组并排上台，点一张 = 只留它，⏎ 确认并跳下一组")
                Text("D 跳到下一场").hintText()
            } else {
                Label("没有待处理的连拍", systemImage: "checkmark.circle").font(.caption).foregroundStyle(AppPalette.pick)
            }
            ThemedDivider(vertical: true).frame(height: 14)
            Toggle("只看待处理", isOn: $pendingTakesOnly)
                .toggleStyle(.button).controlSize(.small)
                .help("只显示还留着 2 张以上没淘汰的场 —— 定完一场它就自动消失。这场共 \(stats.takes) 个多张场、\(stats.photos) 张")
            Toggle("场内按评分", isOn: $takeSortByScore)
                .toggleStyle(.button).controlSize(.small)
                .help("每场里评分高的排前面 (表情 > 近似重复里明显更糊的靠后 > 人脸质量 > 锐度)，淘汰的排最后；关掉则按拍摄顺序。缩略图上的 #1 #2 #3 是同一把尺子")
            if bursts > 0 {
                ThemedDivider(vertical: true).frame(height: 14)
                // 进度：这一轮（全场 / 本章）多张连拍定了几场。
                ProgressView(value: Double(decided), total: Double(bursts))
                    .frame(width: 70)
                Text("已定 \(decided)/\(bursts) 场").font(.caption).monospacedDigit().foregroundStyle(AppPalette.secondary)
                    .help((chapter != nil ? "这一章" : "这场拍摄") + "里 \(bursts) 个多张连拍，定完 \(decided) 个")
            }
            Spacer()
            Button((chapter != nil ? "本章接受推荐" : "全部接受推荐")
                   + (rec.takes > 0 ? " (\(rec.takes) 场 · \(rec.rejects) 张废片)" : "")) {
                acceptScope = chapter
                acceptPreview = rec
                showAcceptAllConfirm = true
            }
            .controlSize(.small)
            .disabled(rec.takes == 0)
            .help((chapter != nil ? "只动这一章：" : "") +
                  "一键接受算法的推荐：每个有精选的待处理场，精选留下、其余可用设为废片。你手动标过可用的不动。⌘Z 一次全部撤销")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(AppPalette.bar)
    }

    /// 批量栏改判：改完清掉选中，焦点和多选按数字键一样落到没改的邻居上（keepPlace，不滚动 —— 鼠标在批量栏上）。
    /// 以前焦点不动：焦点那张也在选中里、被筛掉或整场叠掉时，下一次数字键改的是看不见的它。
    private func applyBulk(changing changed: [String], _ apply: () -> Void) {
        let before = visibleIDs
        withAnimation(AppMotion.reverdict) { apply() }
        selectedIDs.removeAll()
        keepPlace(changed: changed, before: before, proxy: nil)
    }

    private var bulkActionBar: some View {
        HStack(spacing: 8) {
            Text("已选 \(selectedIDs.count) 张 → 批量改判:")
            ForEach(Verdict.allCases.reversed(), id: \.self) { v in
                Button(v.rawValue) {
                    applyBulk(changing: Array(selectedIDs)) { store.setOverrideBatch(selectedIDs, v) }
                }
                .buttonStyle(.bordered)
            }
            Button("恢复自动") {
                applyBulk(changing: Array(selectedIDs)) { store.setOverrideBatch(selectedIDs, nil) }
            }
            .buttonStyle(.bordered)
            let groupCandidates = selectionGroupMembers
            // 选中的照片可能落在候选集之外 (单张组)，不能拿总数相减。
            let dropCount = groupCandidates.filter { !selectedIDs.contains($0) }.count
            if dropCount > 0 {
                ThemedDivider(vertical: true).frame(height: 16)
                Button("保留选中 · 其余 \(dropCount) 张设为废片") {
                    applyBulk(changing: groupCandidates) { store.keepOnly(selectedIDs, among: groupCandidates) }
                }
                .buttonStyle(.accentProminent)
                // ⌘⏎ 而不是光秃秃的 ⏎：网格自己用 .onKeyPress(.return) 开大图，
                // 而按钮的 key equivalent 在 keyDown 之前就被吃掉 —— 只要选中了
                // 照片，想按回车看大图就会变成"整组定案"。
                .keyboardShortcut(.return, modifiers: .command)
                .help("把选中这几张定为精选，它们所在的场里其余 \(dropCount) 张全部设为废片 (⌘⏎)。" +
                      "整场算一次改判，⌘Z 一次撤销。可以跨多场：每场各挑一张，一次定案。")
            }
            // 不卡张数：一屏摆不下的，连拍挑选会改成单行左右滚动。
            if selectedIDs.count >= 2 {
                ThemedDivider(vertical: true).frame(height: 16)
                Button("挑选这 \(selectedIDs.count) 张 (C)") { pickSelection() }
                    .buttonStyle(.bordered)
                    .help("进连拍挑选。选中的都在同一场 = 整场挑（选中的先留、其余废，⏎ 确认）；" +
                          "跨场 = 把这几张并排比，点一张只留它")
            }
            alignButton
            Button("拼图 (\(selectedIDs.count))") {
                // 按网格里的顺序递过去（Set 没有顺序）。
                let order = store.items.map(\.id).filter { selectedIDs.contains($0) }
                store.collageRequest = order
            }
            .buttonStyle(.bordered)
            .help("把选中的照片带到「拼图」页，直接排一版（按人脸裁切、主图最大）")
            Button("进托盘 (\(selectedIDs.count))") {
                store.collageTrayRequest = store.items.map(\.id).filter { selectedIDs.contains($0) }
            }
            .buttonStyle(.bordered)
            .help("只把选中的照片放进「拼图」页的托盘，不排版。做相册：顶栏筛「客户选中」、⌘A、点这里，"
                  + "再在拼图页切到相册点「自动编排」（客户选中的一张都不会被拿掉）")
            Spacer()
            Button("取消选择") { selectedIDs.removeAll() }
                .keyboardShortcut(.escape, modifiers: [])
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(AppPalette.bar)
    }

    /// 选了两台机身各一张：「把这两张对成同一时刻」，以照片多的那台为准调另一台的偏移（⌘Z 撤销）。
    @ViewBuilder private var alignButton: some View {
        let ids = Array(selectedIDs)
        if ids.count == 2, let align = store.alignment(ids[0], ids[1]) {
            let shift = BodyClock.formatOffset(align.offset)
            ThemedDivider(vertical: true).frame(height: 16)
            Button("把这两张对成同一时刻") {
                withAnimation(AppMotion.animation(.default)) { store.setBodyOffsets([align.moved.key: align.offset]) }
                selectedIDs.removeAll()
            }
            .buttonStyle(.bordered)
            .help("两台机身同一瞬间拍的这两张（同一次闪光、同一个动作）：以「\(align.reference.name)」为准，「\(align.moved.name)」整台的对时偏移设成 \(shift)，排序、分场、章节跟着重排。⌘Z 撤销，状态栏「N 台机身」里可以再改")
        }
    }

    // MARK: - Chapter timeline (跨章节导航 + 覆盖保护可视化，见 ChapterTimeline.swift)

    /// 「只看这一章」开 / 关。开的时候焦点和滚动落到那一章第一张；关的时候留在原来那张上。
    private func setChapterFilter(_ chapter: Int?, proxy: ScrollViewProxy) {
        let keep = focusedID
        store.chapterFilter = chapter
        selectedIDs.removeAll()
        DispatchQueue.main.async {
            let items = visibleItems
            let target = (chapter == nil ? keep.flatMap { id in items.first { $0.id == id } } : nil) ?? items.first
            if let target {
                focusedID = target.id
                scrollGrid(proxy, target.id, anchor: .center)
            }
        }
    }

    /// 时间轴下面那一条：现在只看哪一章、怎么换、怎么回到全部。
    private func chapterFilterBar(_ segment: BatchStore.ChapterSegment, proxy: ScrollViewProxy) -> some View {
        let year: Bool = ChapterTimelineLayout.spansYears(store.chapterSegments)  // 章节跨年份时带年（EC-07）
        let day = segment.start.map { ChapterTimelineLayout.dayText($0, year: year) + " " } ?? ""
        let title = segment.undated ? "无拍摄时间的照片" : "章节 \(segment.chapter + 1) · \(day)\(segment.timeRange)"
        return HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle.fill").foregroundStyle(AppPalette.accent)
            Text("只看 \(title) · \(segment.count) 张").font(.caption.bold()).monospacedDigit()
            Text("[ ] 换到上一章 / 下一章 · 点时间轴别的段直接换").hintText()
            Spacer()
            Button("显示全部章节") { setChapterFilter(nil, proxy: proxy) }
                .controlSize(.small)
                .keyboardShortcut(.escape, modifiers: [.shift])
                .help("回到全部章节 (⇧Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(AppPalette.accent.opacity(0.14))
    }

    /// 时间轴点了一段：焦点落到当前视图里这一章的第一张。返回 false = 这一章在当前视图
    /// 里一张都没有（判决筛选 / 只看待处理 / 单张收起了），时间轴的卡片会说明原因。
    private func jumpToChapter(_ segment: BatchStore.ChapterSegment, proxy: ScrollViewProxy) -> Bool {
        // 「只看这一章」开着：点别的章 = 换成只看那一章（不然它被筛掉了，跳不过去）。
        if let active = store.activeChapterFilter, active != segment.chapter {
            store.chapterFilter = segment.chapter
            focusedID = nil
            DispatchQueue.main.async {
                if let first = visibleItems.first {
                    focusedID = first.id
                    scrollGrid(proxy, first.id, anchor: .center)
                }
            }
            return true
        }
        let inChapter: (BatchItem) -> Bool = { BatchStore.timelineChapter(of: $0) == segment.chapter }
        if let target = visibleItems.first(where: inChapter) {
            focusedID = target.id
            // 居中：贴顶会被吸顶的分区标题 / 场标题挡住。
            withAnimation(AppMotion.animation(.default)) { scrollGrid(proxy, target.id, anchor: .center) }
            return true
        }
        // 分组模式下这一章只有单张、单张区又收着：展开再跳（等网格铺出来那一拍）。
        guard gridMode == .byGroup, !showSingles, let target = singleItems.first(where: inChapter) else { return false }
        showSingles = true
        focusedID = target.id
        DispatchQueue.main.async {
            withAnimation(AppMotion.animation(.default)) { scrollGrid(proxy, target.id, anchor: .center) }
        }
        return true
    }

    /// 数字键改判后，这张在网格里挪了位置（按判决分区时跳到别的区、被筛选或叠放藏掉）：焦点落到原来
    /// 紧挨着它的下一张（没有就上一张）。不然 ←/→ 会从它的新位置（比如最底下的废片区）接着走，
    /// 刚才看到哪儿就丢了。还在原来两个邻居之间就不动。
    /// 多选按数字键、批量栏一次改了好几张（`changed`）也走这里：以前只管改焦点那张的情形，焦点那张在选中里、
    /// 被筛掉或跟着整场叠掉时焦点留在看不见的照片上，下一次数字键悄悄改它。落不了又看不见了就清掉焦点
    /// （GridSelectionRules.refocus）。`proxy` = nil：不滚动（批量栏是鼠标点的）。
    private func keepPlace(changed: [String], before: [String], proxy: ScrollViewProxy?) {
        switch GridSelectionRules.refocus(focused: focusedID, changed: changed, before: before,
                                          after: visibleIDs) {
        case .stay:
            return
        case .clear:
            focusedID = nil
        case .move(let next):
            focusedID = next
            // 等网格按新判决重新铺一拍再滚：整场叠起来时立刻滚，目标位置还是旧的。
            guard let proxy else { return }
            DispatchQueue.main.async { withAnimation(AppMotion.animation(.default)) { scrollGrid(proxy, next, anchor: .center) } }
        }
    }

    /// keepPlace 的判断（纯函数，`--ux-selftest` 直接测）：nil = 这张还在原来两个邻居之间，不用动；
    /// 否则返回改判前紧跟在它后面、现在还看得见的那张（后面没有就往前找）。
    /// `changed`：这一下一起改了判决的别的照片（多选按数字键、批量栏）。它们跟着一起挪走了，不拿来比位置、
    /// 也先不落上去 —— 不然按判决分区时选中的一串一起跳去精选区，焦点会跟着落到那一串的第二张上。
    nonisolated static func placeAfterChange(of id: String, before: [String], after: [String],
                                             changed: Set<String> = []) -> String? {
        guard let old = before.firstIndex(of: id) else { return nil }
        let visible = Set(after)
        let anchor: (String) -> Bool = { $0 != id && !changed.contains($0) }
        if let new = after.firstIndex(of: id) {
            // 「没挪」= 在两边都还在的照片里，它前后还是原来那两张。只看紧挨着的邻居不行：同一场里别的
            // 照片被叠掉 / 展开出来，紧挨着的邻居变了，可它其实没动（审查发现）。
            let earlier = Set(before)
            let prevBefore = before[..<old].last { visible.contains($0) && anchor($0) }
            let nextBefore = before[(old + 1)...].first { visible.contains($0) && anchor($0) }
            let prevAfter = after[..<new].last { earlier.contains($0) && anchor($0) }
            let nextAfter = after[(new + 1)...].first { earlier.contains($0) && anchor($0) }
            if prevBefore == prevAfter && nextBefore == nextAfter { return nil }
        }
        let candidates = Array(before[(old + 1)...]) + Array(before[..<old].reversed())
        // 没改的邻居一张都看不见了（⌘A 以后全改）：退回去落在一起改了的、还看得见的那张上。
        return candidates.first { anchor($0) && visible.contains($0) }
            ?? candidates.first { $0 != id && visible.contains($0) }
    }

    /// [ / ]：从焦点那张所在的章节往前 / 往后跳一章；那一章在当前视图里一张都没有就接着往下找。
    private func jumpChapter(_ delta: Int, proxy: ScrollViewProxy) {
        let segments = store.chapterSegments
        guard !segments.isEmpty else { return }
        // 「只看这一章」开着：[ ] 直接换成上一章 / 下一章（Narrative 的 ←/→ 换场景）。
        if let active = store.activeChapterFilter, let idx = segments.firstIndex(where: { $0.chapter == active }) {
            let next = idx + delta
            guard segments.indices.contains(next) else { return }
            _ = jumpToChapter(segments[next], proxy: proxy)
            return
        }
        let current = focusedID.flatMap { store.item(withID: $0) }.map(BatchStore.timelineChapter(of:))
        var index = current.flatMap { c in segments.firstIndex { $0.chapter == c } }
            ?? (delta > 0 ? -1 : segments.count)
        while true {
            index += delta
            guard segments.indices.contains(index) else { return }
            if jumpToChapter(segments[index], proxy: proxy) { return }
        }
    }

    private func moveFocus(_ delta: Int, proxy: ScrollViewProxy) {
        let ids = visibleIDs
        guard !ids.isEmpty else { return }
        let next: String
        if let current = focusedID, let idx = ids.firstIndex(of: current) {
            next = ids[max(0, min(ids.count - 1, idx + delta))]
        } else {
            next = ids[0]
        }
        focusedID = next
        // 单步 ←/→ 用最小滚动（不跳行）；按列跨行的 ↑/↓ 居中，别停在吸顶标题底下。
        scrollGrid(proxy, next, anchor: abs(delta) > 1 ? .center : nil)
    }

    /// ↑/↓：上一行 / 下一行里离现在这张最近的那一张（每行照片宽度不一样，按中点的位置找，不按第几列）。
    /// 两种视图同一套：按分组时从一场的最后一行按 ↓ 落进下一场的第一行。
    private func moveFocusVertically(_ direction: Int, proxy: ScrollViewProxy) {
        guard let next = JustifiedRows.vertical(rows: navigationCells(), from: focusedID, direction: direction) else { return }
        focusedID = next
        // 吸顶的分区标题会盖住贴着顶边停下的目标；跨行跳转一律居中。
        scrollGrid(proxy, next, anchor: .center)
    }

    private func openFocused() {
        if let id = focusedID { openInspector(id) }
    }

    /// D：跳到下一个还没定的场（Aftershoot 过重复组的节奏：定完一组，一键下一组）。
    /// 按**场号**找"比当前场晚的第一个待处理"，不按行下标：开着「只看待处理」时，
    /// 定完一场那行立刻消失，焦点那张不在任何行里，按下标找会跳回第一行。
    /// 场号按时间递增，所以"比当前场号大"就是"后面的"。到底了绕回开头。
    private func jumpToNextPendingTake(_ proxy: ScrollViewProxy) {
        if gridMode != .byGroup { gridMode = .byGroup }
        let rows = groupedItems
        let pending = rows.filter { row in
            store.isPendingTake(alive: row.members.filter { $0.verdict != .reject })
        }
        guard !pending.isEmpty else { return }
        let currentTake = focusedID.flatMap { store.item(withID: $0)?.take } ?? lastVisitedTake ?? -1
        let next = pending.first { $0.group > currentTake } ?? pending[0]
        let target = next.members.first { $0.verdict != .reject } ?? next.members[0]
        lastVisitedTake = next.group
        selectedIDs.removeAll()
        focusedID = target.id
        withAnimation(AppMotion.animation(.default)) { scrollGrid(proxy, target.id, anchor: .top) }
    }

    // MARK: 按分组 (每个多张场一个小组，短的并排；单张收在最后)

    /// 按分组时的一块：一行放不下的一场（自己占一块），或者并排的几场。直接是网格那个 LazyVStack 的孩子。
    private struct GroupBlock: Identifiable {
        /// 滚动定位的目标：「take-场号」/「shelf-这一行第一场的场号」；拆开的大场是 TakeShelves.partID。
        let id: String
        /// 这一块里的场：独占一块的只有一场（content = nil，撑满），并排的一行有几场。拆开的大场的一行：那一场（只带这一行）。
        let takes: [ShelfTake]
        /// 拆开的大场里的一行（nil = 整块）。
        var part: TakePart? { takes.first?.part }
    }

    /// 拆开的大场里的一行：第几行、是不是头尾（组头、框的上下边只画在头尾），和整场的两样（不是每一块都去整场算 takeInfo）。
    private struct TakePart {
        let row: Int
        let first: Bool
        let last: Bool
        /// 整场没淘汰的张数（只剩一张时那一格不出「只留这张」）。
        let alive: Int
        let pending: Bool
    }

    /// 小组里的一场：成员、怎么分行。`content` = 小组内容的宽度（独占一块的 = nil，撑满）。
    private struct ShelfTake: Identifiable {
        let entry: TakeGroup
        let rows: [GridRow]
        let content: CGFloat?
        /// 拆开的大场（TakeShelves.splitRows）里的一行；nil = 整场一个小组。
        var part: TakePart? = nil
        var id: Int { entry.group }
    }

    /// 按分组时整页怎么排（TakeShelves）：每一块、每场在哪一块（滚动定位）。`packed`、`groups` 留着给 ↑ ↓ 的行表
    /// （groupNavRows，用到才算：改判以后整页重排，但多半用不着行表）。blocks 和 packed 一一对应，只有拆开的大场
    /// （TakeShelves.splitRows）一行一块。
    private struct GroupLayout {
        var blocks: [GroupBlock] = []
        var anchors: [Int: String] = [:]
        /// 拆开的大场：场号 → 它第一行那一块在 blocks 里的下标（滚动定位找某一张在哪一行）。
        var split: [Int: Int] = [:]
        var packed: [TakeShelves.Block] = []
        var groups: [TakeGroup] = []
    }

    /// store、视图选项、行宽行高、比例版本都没变就是上次那份（和分行缓存同一套键）。
    private var groupLayout: GroupLayout {
        memo.value("groupLayout", key: GridMemo.NavKey(view: viewKey, layout: layoutKey)) { computeGroupLayout() }
    }

    private func computeGroupLayout() -> GroupLayout {
        let groups = groupedItems
        // 整页的比例一把取：没读过的超过 600 张时先按 2:3 排、后台读完再排一次（和按判决同一条路）。
        let flat = aspects(groups.flatMap(\.members))
        var takes: [[CGFloat]] = []
        var offset = 0
        for group in groups {
            takes.append(Array(flat[offset..<(offset + group.members.count)]))
            offset += group.members.count
        }
        let packed = TakeShelves.pack(takes: takes, width: rowWidth + 2 * TakeShelves.pad, target: rowTarget)
        var out = GroupLayout()
        out.packed = packed
        out.groups = groups
        for block in packed {
            switch block {
            case .rows(let index, let rows):
                let group = groups[index]
                let blockID = "take-\(group.group)"
                var gridRows: [GridRow] = []
                for (k, row) in rows.enumerated() {
                    let rowID = "take\(group.group)-\(k)"
                    gridRows.append(GridRow(id: rowID, items: group.members[row.range], widths: row.widths, height: row.height))
                }
                out.anchors[group.group] = blockID
                if gridRows.count > TakeShelves.splitRows {
                    out.split[group.group] = out.blocks.count
                    appendParts(group, gridRows, to: &out)
                } else {
                    out.blocks.append(GroupBlock(id: blockID, takes: [ShelfTake(entry: group, rows: gridRows, content: nil)]))
                }
            case .shelf(let placed):
                // 并排的一行至少有一场（TakeShelves.pack 不出空行）。
                let blockID = "shelf-\(placed.first.map { groups[$0.take].group } ?? -1)"
                var shelf: [ShelfTake] = []
                for item in placed {
                    let group = groups[item.take]
                    let row = GridRow(id: "take\(group.group)-0", items: group.members[...], widths: item.widths, height: item.height)
                    shelf.append(ShelfTake(entry: group, rows: [row], content: item.content))
                    out.anchors[group.group] = blockID
                }
                out.blocks.append(GroupBlock(id: blockID, takes: shelf))
            }
        }
        return out
    }

    /// 大场一行一块（TakeShelves.splitRows）。组头那几样只给第一行算（takeInfo），别的行只要整场的两个数。
    private func appendParts(_ group: TakeGroup, _ rows: [GridRow], to out: inout GroupLayout) {
        let all = store.members(ofTake: group.group)
        let alive = all.filter { $0.verdict != .reject }
        let pending = store.isPendingTake(alive: alive)
        for (k, row) in rows.enumerated() {
            let part = TakePart(row: k, first: k == 0, last: k == rows.count - 1, alive: alive.count, pending: pending)
            let take = ShelfTake(entry: group, rows: [row], content: nil, part: part)
            out.blocks.append(GroupBlock(id: TakeShelves.partID(take: group.group, row: k), takes: [take]))
        }
    }

    /// 拆开的大场里这一张在哪一行那一块（没拆、不在这一场 = nil）。
    private func partTarget(_ layout: GroupLayout, take: Int, id: String) -> String? {
        guard let start = layout.split[take] else { return nil }
        var k = start
        while k < layout.blocks.count, let only = layout.blocks[k].takes.first, let part = only.part, only.entry.group == take {
            if only.rows.contains(where: { row in row.items.contains { $0.id == id } }) { return layout.blocks[k].id }
            if part.last { break }
            k += 1
        }
        return nil
    }

    /// 按分组时 ↑ ↓ 的行表：独占一块的场一行一行，并排的一行算一行（格子中点带着小组的位置）。
    private var groupNavRows: [GridMemo.NavRow] {
        memo.value("groupNav", key: GridMemo.NavKey(view: viewKey, layout: layoutKey)) {
            let layout = groupLayout
            let ids = layout.groups.map { $0.members.map(\.id) }
            var out: [GridMemo.NavRow] = []
            for block in layout.packed {
                switch block {
                case .rows(let index, let rows):
                    let take = layout.groups[index].group
                    for (r, row) in rows.enumerated() {
                        out.append(GridMemo.NavRow(id: "take\(take)-\(r)", cells: JustifiedRows.cells(ids: ids[index], row: row)))
                    }
                case .shelf(let placed):
                    // 并排那一块的 id（和 computeGroupLayout 一样拼：大场拆开以后 blocks 和 packed 不再一一对应）。
                    let shelfID = "shelf-\(placed.first.map { layout.groups[$0.take].group } ?? -1)"
                    out.append(GridMemo.NavRow(id: shelfID, cells: TakeShelves.cells(ids: ids, shelf: placed)))
                }
            }
            return out
        }
    }

    /// 每个多张场一个带边线的小组，本场全部照片横向铺开（放不下自动换行）；一行放得下的场挨着并排（U2）。单张照片
    /// （没有连拍、不用挑）收进最后的折叠区 —— 以前它们也一张一行，一场婚礼里多半是单张，要挑的连拍被冲散。
    /// 鼠标停在照片上点「只留这张」就是定案；要一组一组细看按 C 进连拍挑选。
    /// 每一块直接是网格那个 LazyVStack 的孩子：滚动定位按块的 id 找得到还没铺出来的场。
    @ViewBuilder
    private var groupGrid: some View {
        let singles = singleItems
        ForEach(groupLayout.blocks) { block in
            groupBlockView(block)
                .padding(.bottom, block.part.map { $0.last ? 4 : 0 } ?? 4)
                .id(block.id)
        }
        if !singles.isEmpty {
            singlesHeader(singles).id("singles")
            // 单张区的每一行直接是网格那个 LazyVStack 的孩子（以前包在单张区自己的 LazyVStack 里）：滚动定位按行 id
            // 找得到还没铺出来的行，远跳到某张单张不再先落到单张区中点（R8）。
            if showSingles {
                ForEach(gridRows(singles, prefix: "singles")) { row in
                    rowView(row) { item, width, height in
                        gridCell(item, color: item.verdict.color, groupSize: 1, width: width, height: height, showPick: true)
                    }
                    .padding(.horizontal, TakeShelves.pad)
                }
            }
        }
    }

    /// 一块 = 一个 HStack（独占的场也是：里面只有一个撑满的小组）。两种情况同一个视图类型、每块正好一个视图：
    /// 写成 if / else 的话 Lazy 栈得把每一块都建出来才知道各有几个视图，几千场时方向键每按一下把整页的组头全算一遍。
    private func groupBlockView(_ block: GroupBlock) -> some View {
        HStack(alignment: .top, spacing: TakeShelves.gap) {
            ForEach(block.takes) { take in
                if let part = take.part {
                    // 拆开的大场的一行。
                    takePart(take, part)
                } else {
                    takeBox(take)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static let takeTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// 一场的组头要用的东西，算一次（组头有三种宽度的写法、右键菜单也要）。
    private struct TakeInfo {
        let take: Int
        /// 网格里这一场现在看得见的（可能被判决筛选过 / 叠起来过）。
        let members: [BatchItem]
        /// 整场（定案要作用在整场上）。
        let all: [BatchItem]
        let alive: Int
        let picks: [String]
        let pending: Bool
        /// 这一行被叠起来藏掉的废片张数（判决筛选、只看客户选中藏掉的不算 —— 那是你自己要的）。
        let folded: Int
        /// 展开着、可以收起废片。
        let canFold: Bool
        let allSelected: Bool
        let recommended: [String: Verdict]
        let recRejects: Int
    }

    private func takeInfo(_ entry: TakeGroup) -> TakeInfo {
        let take = entry.group, members = entry.members
        // members 可能被判决筛选过 / 叠起来过；定案要作用在整场上，所以另取全部成员。
        let all = store.members(ofTake: take)
        let alive = all.filter { $0.verdict != .reject }
        let pending = store.isPendingTake(alive: alive)
        let unfiltered = store.verdictFilter == nil && !store.clientPickFilter
        let folded = unfiltered ? all.count - members.count : 0
        let canFold: Bool = folded == 0 && !pending && unfiltered && expandedTakes.contains(take) && alive.count < all.count
        let recommended = pending ? store.recommendedDecision(for: all) : [:]
        return TakeInfo(take: take, members: members, all: all, alive: alive.count,
                        picks: all.filter { $0.verdict == .pick }.map(\.id), pending: pending, folded: folded, canFold: canFold,
                        allSelected: members.allSatisfy { selectedIDs.contains($0.id) }, recommended: recommended,
                        recRejects: alive.filter { recommended[$0.id] == .reject }.count)
    }

    // 组头上的几个动作（按钮、右键菜单、「⋯」共用）。

    /// 点标题 = 选中整场（再点取消），批量栏随即出现。
    private func toggleTakeSelection(_ info: TakeInfo) {
        if info.allSelected {
            info.members.forEach { selectedIDs.remove($0.id) }
        } else {
            info.members.forEach { selectedIDs.insert($0.id) }
        }
    }

    /// 一键接受算法的推荐：精选留、你标过可用的留，其余废。快速过场用的。
    /// 点完在网格底下闪一句留了谁、废了几张、⌘Z 撤销（UX-05：窄的小组头上按钮只剩一个对勾，一点同场其余的就废了、这一场
    /// 叠成一张，以前什么都不说。不加确认框 —— 整场一次撤销，确认框留给「全部接受推荐」那种一次动几十场的）。
    private func acceptTake(_ info: TakeInfo) {
        let kept = info.all.filter { (info.recommended[$0.id] ?? .reject) != .reject }.map(\.id)
        let rejected = info.all.filter { info.recommended[$0.id] == .reject && $0.verdict != .reject }.count
        withAnimation(AppMotion.reverdict) { store.applyOverrides(info.recommended, accepted: true) }
        // 定完这一场会叠起来：焦点落到留下的那张上，别停在被叠掉的照片上（←/→ 会从头开始）。
        if let keep = info.all.first(where: { info.recommended[$0.id] == .pick }) { focusedID = keep.id }
        showGridToast(GridSelectionRules.acceptNotice(take: info.take, kept: kept, rejected: rejected),
                      verdict: rejected > 0 ? .reject : .pick)
    }

    private func setTakeExpanded(_ take: Int, _ expanded: Bool) {
        withAnimation(AppMotion.animation(.easeOut(duration: 0.15))) {
            if expanded {
                _ = expandedTakes.insert(take)
            } else {
                _ = expandedTakes.remove(take)
            }
        }
    }

    /// 右键菜单、最窄那种组头的「⋯」：组头上能做的事全在这里。
    @ViewBuilder
    private func takeMenuItems(_ info: TakeInfo) -> some View {
        Button(info.allSelected ? "取消选中这一场" : "选中这一场的 \(info.members.count) 张") { toggleTakeSelection(info) }
        if info.pending {
            Button(info.recRejects > 0 ? "接受推荐 · 废 \(info.recRejects) 张" : "接受推荐") { acceptTake(info) }
        }
        Button(info.pending ? "挑选这一场 (C)" : "复查这一场 (C)") { pickTake(info.take, focus: focus(in: info.members)) }
        if info.folded > 0 {
            Button("显示被废的 \(info.folded) 张") { setTakeExpanded(info.take, true) }
        } else if info.canFold {
            Button("收起废片") { setTakeExpanded(info.take, false) }
        }
    }

    /// 一场 = 一个带边线的小组：组头（场号 / 张数 / 待处理标记 / 接受推荐 / 挑选）+ 照片。
    private func takeBox(_ take: ShelfTake) -> some View {
        let info = takeInfo(take.entry)
        return VStack(alignment: .leading, spacing: 6) {
            // 组头按小组的宽度挑写法：全写 → 短写（按钮只剩图标）→ 最短（场号 + 状态点 + 「⋯」）。两张竖片的小组
            // 最小一档缩略图时只有 150pt 宽。哪种写法都能右键出全部动作。
            ViewThatFits(in: .horizontal) {
                takeHeaderFull(info)
                takeHeaderShort(info)
                takeHeaderTiny(info)
            }
            .contentShape(Rectangle())
            .contextMenu { takeMenuItems(info) }
            // 一场的照片不多，行不用 Lazy：这一场铺出来了，里面每一格都找得到（滚动定位）。行多的大场拆成一行一块（takePart）。
            VStack(alignment: .leading, spacing: 8) {
                ForEach(take.rows) { row in
                    rowView(row) { member, width, height in
                        // groupSize 1：行头已经写了张数，缩略图上再贴 ×N 就重复了。
                        let soleKeeper = member.verdict != .reject && info.alive == 1
                        gridCell(member, color: member.verdict.color, groupSize: 1, width: width, height: height,
                                 keepOnly: !soleKeeper, showPick: true)
                    }
                }
            }
        }
        .frame(width: take.content, alignment: .leading)
        .frame(maxWidth: take.content == nil ? .infinity : nil, alignment: .leading)
        .padding(TakeShelves.pad)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(info.pending ? AppPalette.ink.opacity(0.04) : Color.clear)
        )
        // 每场一圈细边线：并排以后靠它看出哪几张是一场。
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppPalette.ink.opacity(0.09), lineWidth: 1))
        // 待处理的场左边一条线 —— 比 4% 的白底醒目得多，又不和照片争颜色。
        .overlay(alignment: .leading) {
            if info.pending {
                RoundedRectangle(cornerRadius: 2).fill(AppPalette.warning.opacity(0.8)).frame(width: 3).padding(.vertical, 8)
            }
        }
    }

    /// 组头（takeBox 里那一段的同一份，给拆开的大场第一行用；整块的小组 takeBox 一个字没动）。
    private func takeHeader(_ info: TakeInfo) -> some View {
        ViewThatFits(in: .horizontal) {
            takeHeaderFull(info)
            takeHeaderShort(info)
            takeHeaderTiny(info)
        }
        .contentShape(Rectangle())
        .contextMenu { takeMenuItems(info) }
    }

    /// 拆开的大场里的一行照片（同 takeBox 里那一段）。`alive` = 整场没淘汰的张数。
    private func takeRow(_ row: GridRow, alive: Int) -> some View {
        rowView(row) { member, width, height in
            // groupSize 1：行头已经写了张数，缩略图上再贴 ×N 就重复了。
            let soleKeeper = member.verdict != .reject && alive == 1
            gridCell(member, color: member.verdict.color, groupSize: 1, width: width, height: height,
                     keepOnly: !soleKeeper, showPick: true)
        }
    }

    /// 拆开的大场里的一行（TakeShelves.splitRows）：Lazy 栈的一个孩子，滚到哪一行才铺哪一行的格子。第一行带组头；
    /// 框（底色、边线、待处理竖条）每一行只画自己那一截（TakeBoxPiece），拼起来和整块的小组（takeBox）一样。
    private func takePart(_ take: ShelfTake, _ part: TakePart) -> some View {
        let info: TakeInfo? = part.first ? takeInfo(take.entry) : nil
        let pending = part.pending
        return VStack(alignment: .leading, spacing: 6) {
            if let info { takeHeader(info) }
            ForEach(take.rows) { row in
                takeRow(row, alive: part.alive)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, TakeShelves.pad)
        .padding(.top, part.first ? TakeShelves.pad : 0)
        .padding(.bottom, part.last ? TakeShelves.pad : 0)
        .background {
            if pending {
                TakeBoxPiece(first: part.first, last: part.last) {
                    RoundedRectangle(cornerRadius: 8).fill(AppPalette.ink.opacity(0.04))
                }
            }
        }
        .overlay {
            TakeBoxPiece(first: part.first, last: part.last) {
                RoundedRectangle(cornerRadius: 8).strokeBorder(AppPalette.ink.opacity(0.09), lineWidth: 1)
            }
        }
        .overlay(alignment: .leading) {
            if pending {
                TakeBoxPiece(first: part.first, last: part.last) {
                    RoundedRectangle(cornerRadius: 2).fill(AppPalette.warning.opacity(0.8)).frame(width: 3).padding(.vertical, 8)
                }
            }
        }
    }

    /// 组头左边那一截：选中框 + 场号（+ 张数、时间）。点它 = 选中整场。
    private func takeTitleButton(_ info: TakeInfo, count: Bool, time: Bool) -> some View {
        Button { toggleTakeSelection(info) } label: {
            HStack(spacing: 6) {
                Image(systemName: info.allSelected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(info.allSelected ? AppPalette.accent : AppPalette.secondary)
                Text("场 \(info.take)").font(.subheadline.bold())
                if count {
                    Text("\(info.all.count) 张").font(.caption).foregroundStyle(AppPalette.secondary)
                }
                if time, let range = Self.timeRange(info.all) {
                    Text(range).font(.caption2).monospacedDigit().foregroundStyle(AppPalette.secondary)
                }
            }
            .lineLimit(1)
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help(info.allSelected ? "取消选中这一场" : "选中这一场的全部 \(info.members.count) 张")
    }

    /// 待处理是实心胶囊（待处理色底、onWarning 字），已定是淡底胶囊：靠「实心 vs 淡底」和底下文件名前的废片 ✕ 分开。
    /// 以前待处理也是淡底 + 同色字，石墨 3.7:1、相纸 2.5:1，而相纸的待处理橙和废片红看着是一个颜色（TA-06）。
    private func takePill(_ info: TakeInfo, short: Bool) -> some View {
        let fill: Color = info.pending ? AppPalette.warning : AppPalette.pick.opacity(0.2)
        let ink: Color = info.pending ? AppPalette.onWarning : AppPalette.pick
        let text = short ? Self.takeStatusShort(pending: info.pending, picks: info.picks.count)
                         : Self.takeStatusText(pending: info.pending, alive: info.alive, picks: info.picks.count)
        return Text(text)
            .font(.caption2).bold()
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(fill, in: Capsule())
            .foregroundStyle(ink)
            .help(Self.takeStatusText(pending: info.pending, alive: info.alive, picks: info.picks.count))
    }

    /// 全写（独占一块的场、照片多的小组）。
    private func takeHeaderFull(_ info: TakeInfo) -> some View {
        HStack(spacing: 8) {
            takeTitleButton(info, count: true, time: true)
            takePill(info, short: false)
            if info.folded > 0 {
                Button { setTakeExpanded(info.take, true) } label: {
                    Label("显示被废的 \(info.folded) 张", systemImage: "square.stack.3d.up").lineLimit(1).fixedSize()
                }
                .buttonStyle(.plain).font(.caption2).foregroundStyle(AppPalette.secondary)
                .help("这一场定完了，被废的照片叠起来了。点开再看一遍")
            } else if info.canFold {
                Button { setTakeExpanded(info.take, false) } label: {
                    Label("收起废片", systemImage: "rectangle.compress.vertical").lineLimit(1).fixedSize()
                }
                .buttonStyle(.plain).font(.caption2).foregroundStyle(AppPalette.secondary)
            }
            Spacer(minLength: 4)
            if info.pending {
                Button(info.recRejects > 0 ? "接受推荐 · 废 \(info.recRejects) 张" : "接受推荐") { acceptTake(info) }
                    .controlSize(.small)
                    .fixedSize()
                    .help(Self.acceptHelp(picks: info.picks, rejects: info.recRejects))
            }
            Button(info.pending ? "挑选" : "复查") { pickTake(info.take, focus: focus(in: info.members)) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help("整场并排上台细挑 (焦点在本场时按 C 也行)：点一张 = 只留它，⏎ 确认并跳下一组")
        }
    }

    /// 短写（并排的小组）：状态只写「待处理 / 已定」，两个按钮只剩图标。
    private func takeHeaderShort(_ info: TakeInfo) -> some View {
        HStack(spacing: 6) {
            takeTitleButton(info, count: true, time: false)
            takePill(info, short: true)
            if info.folded > 0 {
                Button { setTakeExpanded(info.take, true) } label: {
                    Label("\(info.folded)", systemImage: "square.stack.3d.up").lineLimit(1).fixedSize()
                }
                .buttonStyle(.plain).font(.caption2).foregroundStyle(AppPalette.secondary)
                .help("这一场定完了，被废的 \(info.folded) 张叠起来了。点开再看一遍")
            } else if info.canFold {
                Button { setTakeExpanded(info.take, false) } label: {
                    Image(systemName: "rectangle.compress.vertical")
                }
                .buttonStyle(.plain).font(.caption2).foregroundStyle(AppPalette.secondary)
                .help("收起废片")
            }
            Spacer(minLength: 2)
            if info.pending {
                Button { acceptTake(info) } label: { Image(systemName: "checkmark") }
                    .controlSize(.small)
                    .fixedSize()
                    .help("接受推荐：" + Self.acceptHelp(picks: info.picks, rejects: info.recRejects))
                    .accessibilityLabel("接受推荐")
            }
            Button { pickTake(info.take, focus: focus(in: info.members)) } label: { Image(systemName: "rectangle.stack") }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help((info.pending ? "挑选" : "复查") + "：整场并排上台细挑 (焦点在本场时按 C 也行)：点一张 = 只留它，⏎ 确认并跳下一组")
                .accessibilityLabel(info.pending ? "挑选" : "复查")
        }
    }

    /// 最短（最小一档缩略图的两张竖片）：场号 + 状态点，动作都在「⋯」里（右键也一样）。
    private func takeHeaderTiny(_ info: TakeInfo) -> some View {
        HStack(spacing: 5) {
            takeTitleButton(info, count: false, time: false)
            Circle().fill(info.pending ? AppPalette.warning : AppPalette.pick).frame(width: 7, height: 7)
                .help(Self.takeStatusText(pending: info.pending, alive: info.alive, picks: info.picks.count))
            Spacer(minLength: 0)
            Menu {
                takeMenuItems(info)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            // 中性灰：琥珀色留给选中和主按钮。
            .tint(AppPalette.ink.opacity(0.78))
            .help("这一场：接受推荐、挑选、选中整场")
            .accessibilityLabel("场 \(info.take) 的操作")
        }
    }

    /// 行头状态 pill 的字。单独一个函数：嵌套三元 + 插值在视图构建器里类型检查要 20ms，CI 的 Xcode 16 更慢。
    private static func takeStatusText(pending: Bool, alive: Int, picks: Int) -> String {
        if pending { return "待处理 · \(alive) 张没淘汰" }
        return picks == 0 ? "已定" : "已定 · 精选 \(picks)"
    }

    /// 并排的小组里那个短的：只写「待处理 / 已定」。
    private static func takeStatusShort(pending: Bool, picks: Int) -> String {
        pending ? "待处理" : "已定"
    }

    /// 行头「接受推荐」的说明。单独拼：放在视图构建器里一长串 + 连接，CI 的 Xcode 16 类型检查会超时。
    private static func acceptHelp(picks: [String], rejects: Int) -> String {
        let keep = "留下本场现在的精选（\(picks.joined(separator: "、"))）和你标过可用的，"
        let rest = rejects > 0 ? "其余 \(rejects) 张设为废片。" : "这一场就算定了。"
        return keep + rest + "整场一次改判，⌘Z 一次撤销"
    }

    /// 缩略图悬停条上的 ★ / ● / ✕：只改这一张。已经是这个**人工**判决就不重复写一条撤销记录；
    /// 自动判的点亮着的那个，等于把它钉成人工判决（以后拧滑杆不再跟着动），记一步撤销。
    /// 改的是焦点那张：和数字键一样焦点留在原位（`placeAfterChange`），不然按判决分区时它跳去废片区，
    /// ←/→ 从那儿接着走。不滚动 —— 鼠标就停在这儿。
    private func setFromHover(_ id: String, _ verdict: Verdict) {
        guard store.item(withID: id)?.verdict != verdict || store.overrides[id] != verdict else { return }
        let before = id == focusedID ? visibleIDs : nil
        withAnimation(AppMotion.reverdict) { store.setOverrideBatch([id], verdict) }
        if let before, let next = Self.placeAfterChange(of: id, before: before, after: visibleIDs) {
            focusedID = next
        }
    }

    /// 「只留这张」：它精选，本场其余全部废片（整场一条撤销记录）。
    private func keepOnly(_ id: String, inTake members: [BatchItem]) {
        store.applyOverrides(Dictionary(members.map { ($0.id, $0.id == id ? Verdict.pick : .reject) },
                                        uniquingKeysWith: { first, _ in first }))
    }

    /// 单张照片折叠区的标题（照片的行在 groupGrid 里，直接挂在网格的 LazyVStack 上）。
    private func singlesHeader(_ singles: [BatchItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(AppMotion.animation(.easeOut(duration: 0.15))) { showSingles.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showSingles ? "chevron.down" : "chevron.right")
                        .font(.caption.bold()).frame(width: 12)
                    Text("单张 \(singles.count)").font(.subheadline.bold())
                    Text("没有连拍、不用挑，收在这里免得把要挑的连拍冲散").font(.caption).foregroundStyle(AppPalette.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(showSingles ? "收起单张" : "展开看这 \(singles.count) 张单张照片")
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    static func timeRange(_ members: [BatchItem]) -> String? {
        let times = members.compactMap(\.captureTime)
        guard let first = times.min(), let last = times.max() else { return nil }
        let a = takeTimeFormatter.string(from: first)
        return first == last ? a : "\(a)–\(takeTimeFormatter.string(from: last))"
    }

    /// 两条角标各一个 tooltip，代替以前每个小图标各挂一个（一格 8 个 .help）。
    static func statusHelp(rank: Int?, manual: Bool, client: Bool, pick: Bool, groupSize: Int,
                           note: String? = nil) -> String {
        var parts: [String] = []
        if let rank { parts.append("本场评分第 \(rank)") }
        if manual { parts.append("人工改判") }
        // 客户在确认表上写的备注（修图要求）跟着紫心一起看。
        if client { parts.append(note.map { "客户选中（备注：\($0)）" } ?? "客户选中") }
        if pick { parts.append("精选") }
        if groupSize > 1 { parts.append("同场 \(groupSize) 张") }
        return parts.joined(separator: " · ")
    }

    /// 网格一格给读屏软件念的名字（UX-12）：文件名，判决（废片带理由），本场第几名（共几张），人工改判，客户选中。
    /// 格子里那些角标（名次、手、紫心、理由图标）是一串没名字的图，读屏软件念不出来，都并进这一句。
    nonisolated static func cellAccessibilityName(id: String, verdict: Verdict, reasons: [String], rank: Int?,
                                                  groupSize: Int, manual: Bool, client: Bool) -> String {
        // 拆开写：数组字面量里套三元和一串 + ，CI 的 Swift 6.1.2 类型检查会慢。
        var what: String = verdict.rawValue
        if !reasons.isEmpty { what += "（" + reasons.joined(separator: "、") + "）" }
        var parts: [String] = [id, what]
        if let rank {
            parts.append(groupSize > 1 ? "本场第 \(rank) 名（共 \(groupSize) 张）" : "第 \(rank) 名")
        } else if groupSize > 1 {
            parts.append("同场 \(groupSize) 张")
        }
        if manual { parts.append("人工改判") }
        if client { parts.append("客户选中") }
        return parts.joined(separator: "，")
    }

    static func infoHelp(_ item: BatchItem, closed: Int) -> String {
        var parts: [String] = item.rejectReasons.map(BatchStore.reasonLabel)
        if !item.vlmRescued.isEmpty { parts.append("复审平反: " + item.vlmRescued.joined(separator: "、")) }
        if item.slowShutter { parts.append("快门低于安全快门 (1/焦距)，易糊") }
        if item.tilted { parts.append(String(format: "水平线倾斜 %.1f°", item.horizonDeg ?? 0)) }
        if closed > 0 { parts.append("\(item.faces.count) 张脸里 \(closed) 张闭眼") }
        else if closed == 0 { parts.append("\(item.faces.count) 张脸全部睁眼") }
        return parts.joined(separator: " · ")
    }

    /// Reject reasons as compact icon badges — the text version wrapped and
    /// cluttered the grid. Full text lives in the tooltip and the inspector.
    static func reasonIcon(_ reason: String) -> String {
        if reason.contains("连拍重复") { return "square.stack.3d.down.right" }
        if reason.contains("闭眼") { return "eye.slash" }
        if reason.contains("虚焦") { return "minus.magnifyingglass" }
        if reason.contains("欠曝") { return "sun.min.fill" }
        if reason.contains("过曝") { return "sun.max.circle.fill" }
        if reason.contains("曝光") { return "sun.max.fill" }
        if reason.contains("人脸质量") { return "person.crop.circle.badge.exclamationmark" }
        if reason.contains("VLM") { return "sparkles" }
        return "exclamationmark.triangle"
    }

    /// Items of one verdict section, narrowed by the borderline filter and (for
    /// rejects) the active reason filter. Shared with keyboard navigation.
    private func sectionItems(_ verdict: Verdict) -> [BatchItem] {
        memo.value("section-" + verdict.rawValue) { computeSectionItems(verdict) }
    }

    /// 这个分区的 id 序列（分行缓存按它认是不是同一批）。
    private func sectionIDs(_ verdict: Verdict) -> [String] {
        memo.value("sectionIDs-" + verdict.rawValue) { sectionItems(verdict).map(\.id) }
    }

    private func computeSectionItems(_ verdict: Verdict) -> [BatchItem] {
        // 分区下标在 Derived 里；这里只对本分区做筛选（以前每个分区各扫一遍全部）。
        let items = store.items
        var matching = (store.byVerdict[verdict] ?? []).compactMap { idx -> BatchItem? in
            guard idx < items.count, items[idx].verdict == verdict else { return nil }
            return items[idx]
        }
        if store.borderlineFilter {
            matching = matching.filter { store.isBorderline($0) }
        }
        if store.clientPickFilter {
            matching = matching.filter { store.clientPicks.contains($0.id) }
        }
        if let chapter = store.activeChapterFilter {
            matching = matching.filter { BatchStore.timelineChapter(of: $0) == chapter }
        }
        if verdict == .reject, let reason = store.reasonFilter {
            matching = matching.filter { $0.rejectReasons.contains(reason) }
        }
        return matching
    }

    @ViewBuilder
    private func verdictSection(_ verdict: Verdict, color: Color) -> some View {
        let matching = sectionItems(verdict)
        let takeSizes = store.takeSizes
        if !matching.isEmpty || (verdict == .reject && store.reasonFilter != nil) {
            Section {
                ForEach(gridRows(matching, ids: sectionIDs(verdict), prefix: verdict.rawValue)) { row in
                    rowView(row) { item, width, height in
                        gridCell(item, color: color, groupSize: takeSizes[item.take] ?? 1, width: width, height: height)
                    }
                }
            } header: {
                HStack(spacing: 6) {
                    Image(systemName: verdict.symbol).font(.caption.bold()).foregroundStyle(color)
                    Text(verdict.rawValue).font(.headline)
                    Text("\(matching.count)").font(.headline).foregroundStyle(AppPalette.secondary)
                    if verdict == .reject {
                        reasonChips
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 10).padding(.bottom, 6)
                // 吸顶时要盖住下面滚过的缩略图。
                .background(AppPalette.canvas)
            }
        }
    }

    /// Per-reason kill counts as clickable filter chips — "audit all 闭眼 kills
    /// in one pass" instead of scanning badges thumbnail by thumbnail.
    private var reasonChips: some View {
        let counts = store.reasonCounts
        return HStack(spacing: 4) {
            ForEach(BatchStore.reasonOrder.filter { counts[$0] != nil }, id: \.self) { reason in
                let active = store.reasonFilter == reason
                Button {
                    store.reasonFilter = active ? nil : reason
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: Self.reasonIcon(reason)).font(.caption2)
                        Text("\(BatchStore.reasonLabel(reason)) \(counts[reason]!)").font(.caption)
                    }
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(active ? AppPalette.reject.opacity(0.35) : AppPalette.ink.opacity(0.08), in: Capsule())
                    .overlay(Capsule().stroke(active ? AppPalette.reject : .clear, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(active ? "点击取消筛选" : "只看因「\(BatchStore.reasonLabel(reason))」被标记的照片")
            }
        }
    }

    /// 一格（GridCell）：画出来要用的值在这里取好传进去，GridCell 按值比、没变的格子不重算 body（优化分析 NP4）。
    /// `showPick`：角标里带不带精选的绿星 —— 按判决时照片就在「精选」分区里、文件名前面也有，不再重复；按分组时带。
    private func gridCell(_ item: BatchItem, color: Color, groupSize: Int, width: CGFloat, height: CGFloat,
                          keepOnly: Bool = false, showPick: Bool = false) -> some View {
        let client = store.clientPicks.contains(item.id)
        // 分行时已经读过（或者后台正在读：读完加 aspectEpoch，这里跟着重算）—— 不在建格子时碰文件。
        let aspect = PhotoAspect.known(path: item.previewPath) ?? PhotoAspect.fallback
        return GridCell(item: item, thumbGeneration: ThumbCache.generation(of: item.previewPath),
                        color: color, groupSize: groupSize, width: width, height: height,
                        letterbox: !JustifiedRows.aspectRange.contains(aspect),
                        isSelected: selectedIDs.contains(item.id), isFocused: focusedID == item.id,
                        rank: store.takeRank[item.id], manual: store.isManual(item.id), client: client,
                        note: client ? store.clientNotes[item.id] : nil, keepOnly: keepOnly, compact: width < 150,
                        showPick: showPick, viewport: viewport, actions: cellActions)
            .equatable()
    }

    /// 格子上的双击、单击、悬停判决、「只留这张」：按下去那一刻才读 store 和焦点 —— GridCell 没重算时手里拿的是
    /// 早先那一份闭包，读到的照样是现在的状态（@State、store 都是同一份）。「只留这张」的整场成员也是那一刻现取。
    private var cellActions: GridCell.Actions {
        GridCell.Actions(
            open: { id in openInspector(id) },
            click: { id in handleClick(ids: [id], anchorID: id) },
            set: { id, verdict in setFromHover(id, verdict) },
            keepOnly: { id in
                guard let take = store.item(withID: id)?.take else { return }
                let all = store.members(ofTake: take)
                withAnimation(AppMotion.reverdict) { keepOnly(id, inTake: all) }
                focusedID = id
            },
            menuState: menuState)
    }

    // MARK: 格子的右键菜单（优化分析 GP-07 / UX-02）

    /// 右键菜单动哪几张（GridSelectionRules.menuTargets）：按的那一刻现取选中。
    private func menuScope(_ id: String) -> GridSelectionRules.MenuTargets {
        GridSelectionRules.menuTargets(clicked: id, selected: selectedIDs, visible: visibleIDs)
    }

    /// 这几张的原片文件（RAW+JPG 双存两个都给，GridHandoff.originals）。
    private func originalFiles(_ ids: [String]) -> [URL] {
        ids.compactMap { store.item(withID: $0) }.flatMap { GridHandoff.originals(rawPath: $0.rawPath, decodePath: $0.decodePath) }
    }

    /// 按在这一张上拖出去（GridDragOut.swift）：和右键菜单同一个范围（在选中里 = 选中的全部），每个原片文件带上这张的
    /// 预览路径（拖影用缓存里现成的缩略图）。鼠标监听里调，在 body 外面：读的是现在的选中。
    private func dragFiles(_ id: String) -> [(url: URL, preview: String)] {
        menuScope(id).ids.compactMap { store.item(withID: $0) }.flatMap { item in
            GridHandoff.originals(rawPath: item.rawPath, decodePath: item.decodePath).map { (url: $0, preview: item.previewPath) }
        }
    }

    /// 右键一格弹出来的：改判、看单张、从这张开始审片、挑这一场、在访达中显示、用…打开、复制文件名、拼图。
    /// 右键的这张在选中里 = 对选中的全部（头一行写张数）；不在 = 只对它，选中不动（GridSelectionRules.menuTargets）。
    /// 菜单弹出时才建（CellMenu），这里不改焦点、不改选中 —— 只有点了哪一项才动。
    /// 这是菜单的 body（CellMenu 里调）：标题、置灰只用传进来的 `selected`（GridMenuState 抄的）和 store，不读批量页的
    /// @State —— 在别的视图的 body 里经由抓着的旧一份批量页读 @State，读到的可能是旧值（实测过一次：选中 1 张时读出 0）；
    /// 点下去的动作在 body 外面跑，现取动哪几张（menuScope）。
    @ViewBuilder
    private func cellMenuItems(_ id: String, selected: Set<String>) -> some View {
        let inSelection = selected.contains(id)
        let count = inSelection ? selected.count : 1
        let item = store.item(withID: id)
        if count > 1 {
            Text(Self.menuSelectedTitle(count))
        } else if !inSelection, !selected.isEmpty {
            Text(Self.menuOnlyThisTitle(selected.count))
        }
        ForEach(Verdict.allCases.reversed(), id: \.self) { v in
            Button(v.rawValue) { menuSetVerdict(id, v) }
        }
        // 多张时不按「有没有手判过的」置灰：选中的别的照片改了判决，这一格不重算，置灰会是旧的。
        Button("恢复自动") { menuSetVerdict(id, nil) }
            .disabled(count <= 1 && !store.isManual(id))
        Divider()
        Button("看单张") { openInspector(id) }
        Button("从这张开始审片") {
            focusedID = id
            enterReview()
        }
        if count >= 2 {
            Button(Self.menuPickTitle(count)) { pickSelection() }
        } else if let take = item?.take, (store.takeSizes[take] ?? 0) >= 2 {
            Button("挑选这一场 (C)") { pickTake(take, focus: id) }
        }
        Divider()
        // 置灰只看右键的这一张的原片在不在（⌘A 几千张时不在弹菜单时挨个 stat）；点下去对全部，不在的跳过。
        let here = item.map { GridHandoff.originals(rawPath: $0.rawPath, decodePath: $0.decodePath) } ?? []
        Button("在访达中显示") { AppRuntime.revealInFinder(originalFiles(menuScope(id).ids)) }
            .disabled(here.isEmpty)
        openWithMenu(id, kinds: openKinds(id, inSelection ? selected : []), available: item.flatMap { GridHandoff.primary(rawPath: $0.rawPath) } != nil)
        Menu("复制文件名") {
            ForEach(FilenameList.Format.allCases) { format in
                Button(format.title) { store.copyFilenameList(menuScope(id).ids, format: format) }
            }
        }
        Divider()
        if count >= 2 {
            Button(Self.menuCollageTitle(count)) { store.collageRequest = menuScope(id).ids }
        }
        Button(count >= 2 ? "拼图 · 只放进托盘" : "拼图 · 放进托盘") { store.collageTrayRequest = menuScope(id).ids }
    }

    /// 「用…打开」按哪几种文件挑 app：右键这张的原图打头（默认 app 按它），选中里别的扩展名各一个（只看扩展名、不碰文件）。
    private func openKinds(_ id: String, _ selected: Set<String>) -> [URL] {
        var urls: [URL] = []
        var seen = Set<String>()
        for other in [id] + Array(selected) {
            guard let path = store.item(withID: other)?.rawPath else { continue }
            let url = URL(fileURLWithPath: path)
            if seen.insert(url.pathExtension.lowercased()).inserted { urls.append(url) }
        }
        return urls
    }

    /// 「用…打开 ▸」：能开这几种原片的 app（GridHandoff.apps，弹菜单时现查），点一个 = 把原片（RAW+JPG 只开 RAW）交给它打开。
    @ViewBuilder
    private func openWithMenu(_ id: String, kinds: [URL], available: Bool) -> some View {
        let apps = available ? GridHandoff.apps(toOpen: kinds) : []
        Menu("用…打开") {
            if apps.isEmpty {
                Text(available ? "没有能打开它的 app" : "原片不在了（盘没挂上，或者被挪走了）")
            }
            ForEach(apps) { app in
                Button {
                    let now = menuScope(id).ids.compactMap { store.item(withID: $0).flatMap { GridHandoff.primary(rawPath: $0.rawPath) } }
                    GridHandoff.open(now, with: app, store: store)
                } label: {
                    Label {
                        Text(app.isDefault ? app.name + "（默认）" : app.name)
                    } icon: {
                        Image(nsImage: GridHandoff.icon(app))
                    }
                }
            }
        }
        .disabled(!available)
    }

    /// 右键菜单的改判：对选中的 = 和批量栏一样（改完清掉选中、焦点落到没改的邻居）；只对这一张 = 和悬停条一样。
    private func menuSetVerdict(_ id: String, _ verdict: Verdict?) {
        let scope = menuScope(id)
        if scope.fromSelection {
            applyBulk(changing: scope.ids) { store.setOverrideBatch(scope.ids, verdict) }
            return
        }
        if let verdict {
            setFromHover(id, verdict)
            return
        }
        guard store.isManual(id) else { return }
        let before = id == focusedID ? visibleIDs : nil
        withAnimation(AppMotion.reverdict) { store.setOverrideBatch([id], nil) }
        if let before, let next = Self.placeAfterChange(of: id, before: before, after: visibleIDs) {
            focusedID = next
        }
    }

    // 菜单标题单独拼：放在视图构建器里的字符串插值，CI 的 Xcode 16 类型检查会慢。
    private static func menuSelectedTitle(_ count: Int) -> String { "选中的 \(count) 张" }
    private static func menuOnlyThisTitle(_ selected: Int) -> String { "只这一张（不含选中的 \(selected) 张）" }
    private static func menuPickTitle(_ count: Int) -> String { "挑选这 \(count) 张 (C)" }
    private static func menuCollageTitle(_ count: Int) -> String { "拼图 · 排一版（\(count) 张）" }

    // MARK: - Right: controls

    // MARK: - Right panel: thresholds + VLM only. Everything else lives in the
    // top bar / export menu; explanations live in .help tooltips, not captions.

    // 右栏（判废线 / 分组 / 视图与提醒 + VLM）在下面的 BatchControlPanel 里。

    /// 拖进来的东西：文件夹就打开它，照片文件就打开它所在的文件夹。新文件夹直接开始分析；
    /// 分析过的就打开缓存的结果（要重新分析点顶栏「重新分析」）。
    private func openDroppedFolder(_ url: URL) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }
        let folder = isDir.boolValue ? url : url.deletingLastPathComponent()
        guard !store.isRunning else {
            store.lastError = "正在处理中，先点“取消”再换文件夹"
            return
        }
        // 没切成（这一场还有改动没存上）：别对着原来那一场接着分析。
        guard store.switchSession(to: folder) else { return }
        if store.items.isEmpty { store.runAnalysis() }
    }

    private func pickFolder() {
        modalPanelOpen = true
        defer { modalPanelOpen = false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            // 没切成（这一场还有改动没存上）：下面的「已有分析结果」会说成新选的那个文件夹。
            guard store.switchSession(to: url) else { return }
            // 选的文件夹在原路径上、按它认出的是已经改名 / 挪走的那一场（红条说了要改名再开）：不问「已有分析结果、要重新分析吗」
            // —— 标题说的是选的这个文件夹，点「重新分析」分析的却是挪走的那一场，红条还被清掉（审查）。
            if store.lastSwitchOpenedElsewhere != nil { return }
            // A folder with no cached session shows an empty grid until analysis
            // runs — users read that as "选了没反应", so kick it off right away.
            if store.items.isEmpty {
                store.runAnalysis()
            } else {
                // Re-picking an analyzed folder used to silently show the same
                // cached grid — also read as "没反应". Ask instead: re-analysis
                // is incremental (unchanged photos are skipped), so it's cheap
                // when the folder gained new photos.
                let alert = NSAlert()
                alert.messageText = "「\(url.lastPathComponent)」已有分析结果"
                alert.informativeText = "已加载缓存的 \(store.items.count) 张。要重新分析吗？" +
                    "未改动的照片会自动跳过，只分析新增或修改过的部分。"
                alert.addButton(withTitle: "重新分析")
                alert.addButton(withTitle: "查看现有结果")
                if alert.runModal() == .alertFirstButtonReturn {
                    store.runAnalysis()
                }
            }
        }
    }

    /// 「重新定位文件夹…」：选这一场的照片现在在哪（审查 S04）。面板从原来那一级（还在的话）开始找。
    private func relocateSession(_ session: BatchStore.SessionEntry) {
        modalPanelOpen = true
        defer { modalPanelOpen = false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "「\(session.name)」的照片现在在哪个文件夹？"
        panel.prompt = "重新定位"
        let parent = URL(fileURLWithPath: session.path).deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: parent.path) { panel.directoryURL = parent }
        if panel.runModal() == .OK, let url = panel.url {
            store.relocateSession(session, to: url)
        }
    }

    /// `ids` 给定 = 只导这几张（「选中的照片」，大场次分批发）。
    private func exportContactSheet(includeUsable: Bool, ids: [String]? = nil) {
        // 带水印：点的这一下在主线程拍水印页的快照（之后改水印页不影响这一张）。开着却没东西可画就不导 ——
        // 不悄悄发出去一张没水印的。
        let watermark = proofWatermarkOn ? proofWatermark?() : nil
        if proofWatermarkOn, proofWatermark != nil, watermark == nil {
            store.lastError = "「带水印」开着，可水印页没有能画的签名或文字（没选签名图、签名图读不到都算）：去水印页看一下，或者把「带水印」关掉"
            return
        }
        modalPanelOpen = true      // 存储卡导完别在保存面板开着时切场次（导出的会变成新场次的）
        defer { modalPanelOpen = false }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "选片确认_\(store.photoDir?.lastPathComponent ?? "").html"
        if let htmlType = UTType(filenameExtension: "html") {
            panel.allowedContentTypes = [htmlType]
        }
        // 套餐张数：默认这一场上次导出那张表填的。
        let accessory = ProofSheetSaveAccessory(quota: store.proofSheets.last?.quota)
        panel.accessoryView = accessory.view
        if panel.runModal() == .OK, let url = panel.url {
            store.exportContactSheet(to: url, includeUsable: includeUsable, ids: ids, quota: accessory.quota,
                                     watermark: watermark)
        }
    }

    // MARK: - 客户选片闭环：确认表 → 导入客户选择 → 复制文件名清单 / 复制原片

    /// 「客户」菜单（优化分析 NU5 以前是「导出」菜单的第二段）。确认表的大小按每张约 120 KB 先估给你看。
    /// 菜单跟着整页重绘（方向键每按一下都算），这里只数张数；照片 id 等点了再取。
    @ViewBuilder
    private var clientMenuItems: some View {
        let counts = store.verdictCounts
        let keepers = counts.pick + counts.usable
        let selectedCount = selectedIDs.count
        let marked = proofWatermarkOn && proofWatermark != nil
        Menu("导出选片确认表 (HTML)") {
            Button("仅精选 (\(counts.pick) 张 · \(ProofSheetPage.estimate(counts.pick, watermark: marked)))...") {
                exportContactSheet(includeUsable: false)
            }
            .disabled(counts.pick == 0)
            Button("精选 + 可用 (\(keepers) 张 · \(ProofSheetPage.estimate(keepers, watermark: marked)))...") {
                exportContactSheet(includeUsable: true)
            }
            .disabled(keepers == 0)
            Button("选中的照片 (\(selectedCount) 张 · \(ProofSheetPage.estimate(selectedCount, watermark: marked)))...") {
                exportContactSheet(includeUsable: false, ids: selectedInGridOrder)
            }
            .disabled(selectedCount == 0)
            if let proofWatermark {
                Divider()
                // 水印页没签名也没文字：开不了（已经开着的照样能关）。
                let available = proofWatermark() != nil
                Toggle(available ? "带水印（用水印页的签名）" : "带水印（水印页没有能用的签名或文字）", isOn: $proofWatermarkOn)
                    .disabled(!available && !proofWatermarkOn)
                    .help("每张小样左下角淡淡地压一个水印页的签名 / 文字（不平铺、不挡脸，右上角留给客户点的 ♥）；" +
                          "只画在确认表里，预览和原片都不动。相框、画布比例不带过来")
            }
        }
        .disabled(store.isRunning)
        Button("导入客户选择...") { showClientImport = true }
            .disabled(store.items.isEmpty || store.isRunning)
        if store.clientPickCount > 0 {
            Button("清除客户选中 (\(store.clientPickCount))") { store.clearClientPicks() }
        }
        // 当前筛选下有几张：要扫一遍全部照片，按 store 变没变记着（以前方向键每按一下扫一遍，7980 张时是顶栏里最贵的一样）。
        let scopeCount = selectedCount > 0 ? selectedCount : memo.value("filteredCount") { store.filteredCount }
        let scope = Self.scopeLabel(store: store, selected: selectedCount, count: scopeCount)
        Menu("复制文件名 (\(scope))") {
            ForEach(FilenameList.Format.allCases) { format in
                Button(format.title) { store.copyFilenameList(deliveryScopeIDs(), format: format) }
            }
        }
        .disabled(scopeCount == 0)
        Button("复制原片到... (\(scope))") { copyOriginals(deliveryScopeIDs()) }
            .disabled(scopeCount == 0 || store.isRunning || store.photoDir == nil)
    }

    /// 选中的照片，按网格顺序（Set 没有顺序）。
    private var selectedInGridOrder: [String] {
        store.items.map(\.id).filter(selectedIDs.contains)
    }

    /// 复制文件名 / 复制原片的范围：选中了照片就是选中的那些，否则是当前筛选（判决、客户选中、本章、临界）。
    /// 分组视图里收起来的单张、叠起来的废片照样算（筛选选得出来就算）。
    private func deliveryScopeIDs() -> [String] {
        selectedIDs.isEmpty ? store.filteredItems().map(\.id) : selectedInGridOrder
    }

    private static func scopeLabel(store: BatchStore, selected: Int, count: Int) -> String {
        guard selected == 0 else { return "选中的 \(selected) 张" }
        var parts: [String] = []
        if store.activeChapterFilter != nil { parts.append("本章") }
        if store.clientPickFilter { parts.append("客户选中") }
        if let verdict = store.verdictFilter { parts.append(verdict.rawValue) }
        if store.borderlineFilter { parts.append("临界") }
        let name = parts.isEmpty ? "全部" : parts.joined(separator: "·")
        return name + " \(count) 张"
    }

    /// 「复制原片到…」：选目标文件夹（记住上次的，没有就从拍摄文件夹旁边开始），然后后台复制。
    private func copyOriginals(_ ids: [String]) {
        modalPanelOpen = true      // 存储卡导完别在选文件夹时切场次
        defer { modalPanelOpen = false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "复制到这里"
        let whereTo = store.isCardSession
            ? "照片在存储卡上：请选一个不在卡上的文件夹（复制到卡上的不收，格式化卡就没了）"
            : "不能选拍摄文件夹里面（下次分析会当成新照片），可以在旁边新建一个精修文件夹"
        panel.message = "把 \(ids.count) 张的原片（RAW+JPG 和旁边的 .xmp 一起）复制过去：只复制、不移动，同名不覆盖。" + whereTo
        // 卡上的一场不从拍摄文件夹旁边（卡的 DCIM）开（审查 S07）
        panel.directoryURL = store.copyPanelStartFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.copyOriginals(ids, to: url)
    }

    /// nil = ask for a folder; otherwise export straight into it.
    private func exportJPEGs(to target: URL?) {
        // 范围在点按钮这一下定（面板关了以后选中不会再变，先取出来）。
        let scope = JPEGScopeChoice.resolve(jpegScope, in: jpegScopeChoices, includeUsable: jpegIncludeUsable)
        let ids = jpegScopeIDs(scope)
        modalPanelOpen = true      // 存储卡导完别在保存面板开着时切场次（导出的会变成新场次的）
        defer { modalPanelOpen = false }
        var folder = target
        if folder == nil {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "导出到此文件夹"
            panel.message = "不能选拍摄文件夹里面（勾了覆盖会换掉原片，下次分析也会当成新照片）；" +
                "拍摄文件夹下的「\(ImageLoader.jpegExportSubfolder)」可以。" +
                (jpegOverwrite ? "" : "里面有上次导出的照片时，会在里面新建文件夹放这次的")
            panel.directoryURL = store.photoDir
            guard panel.runModal() == .OK, let url = panel.url else { return }
            folder = url
        }
        guard let folder else { return }
        // 勾了几套预设（GP-09）：每套进自己的子文件夹；一个都没勾 = 按面板上的设置导一套（和以前一样）。
        let sets = jpegPresets.checkedSets
        if !sets.isEmpty {
            store.exportJPEGSets(to: folder, sets: sets, includeUsable: jpegIncludeUsable, overwrite: jpegOverwrite, ids: ids)
            return
        }
        store.exportJPEGs(to: folder, includeUsable: jpegIncludeUsable, options: jpegOptions.wrappedValue,
                          overwrite: jpegOverwrite, ids: ids)
    }
}

// MARK: - 顶栏量宽度

/// 拆开的大场（TakeShelves.splitRows）一行一块以后，小组那一圈框（底色、边线、待处理竖条）每块只画自己那一截：照整框的样子画，
/// 上下伸出去的部分剪掉（圆角只留在头尾两块）；不是第一行的往上多画一个行距 —— 网格 Lazy 栈两个孩子之间那 8pt
/// （BatchView.gridArea 的 spacing，和整块小组里行与行之间的 8 一样）不属于谁，不补上边线就断开。各块正好接上、不重叠
/// （边线是 9% 的白，叠一层就看得出来）。
private struct TakeBoxPiece<Content: View>: View {
    let first: Bool
    let last: Bool
    let content: Content

    /// 剪掉的那一截：比圆角（8）、竖条离上下边的 8pt 都长。
    private static var overhang: CGFloat { 24 }
    /// 网格 Lazy 栈相邻两个孩子之间的空。
    private static var rowGap: CGFloat { 8 }

    init(first: Bool, last: Bool, @ViewBuilder content: () -> Content) {
        self.first = first
        self.last = last
        self.content = content()
    }

    var body: some View {
        content
            .padding(.top, first ? 0 : -Self.overhang)
            .padding(.bottom, last ? 0 : -Self.overhang)
            .clipped()
            .padding(.top, first ? 0 : -Self.rowGap)
    }
}

/// 量顶栏某一档要多宽的替身（BatchView.barProbes）：按内容自己的宽度排（fixedSize），量到了报回去。
/// 只在 Key 变了才重算：里面是一整条顶栏，不能跟着方向键、改判每下重建。
private struct TopBarProbe: View, Equatable {
    /// 顶栏里会改变宽度的那几样。
    struct Key: Equatable {
        var running: Bool
        var empty: Bool
        var hasFolder: Bool
        var clientPicks: Int
        var clientFilter: Bool
        var pending: Int
        var chapter: Bool
        var sort: String
        var sortWidth: CGFloat
    }

    let key: Key
    let content: () -> AnyView
    let onWidth: (CGFloat) -> Void

    static func == (a: TopBarProbe, b: TopBarProbe) -> Bool { a.key == b.key }

    var body: some View {
        content()
            .fixedSize()
            .background(GeometryReader { geo in
                Color.clear.onChange(of: geo.size.width, initial: true) { onWidth(geo.size.width) }
            })
    }
}

private extension View {
    /// 顶栏按钮的快捷键：量宽度的替身不挂（同一个快捷键挂两份）。
    @ViewBuilder func barShortcut(_ key: KeyEquivalent, _ modifiers: EventModifiers, live: Bool) -> some View {
        if live {
            keyboardShortcut(key, modifiers: modifiers)
        } else {
            self
        }
    }

    /// 复盘的弹出框。弹出框里要回到琥珀（这一排图标按钮的 tint 是中性灰，不挡的话进度条跟着变浅灰，R9）。
    func barStatsPopover<Content: View>(_ isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        popover(isPresented: isPresented) { content().tint(AppPalette.accent) }
    }
}

// MARK: - 网格的记忆

/// 按分组时的一场（只有多张的场）。
struct TakeGroup {
    let group: Int
    let members: [BatchItem]
}

/// 网格里「看得见哪些照片、什么顺序、怎么分行」的记忆（优化分析 2026-11-10 R3）。这些以前都是批量页的计算属性：每按一下
/// 方向键，可见顺序、三个分区、分行各算两三遍（7980 张时一下 3 亿条指令里大半是它们），而焦点挪一格它们根本没变。
/// 现在按「store 变过几回（revision）+ 视图选项」记住：store 的任何 @Published 要变之前（objectWillChange，SwiftUI 自己
/// 也靠它重算视图）revision 加一，记着的全部作废。批量页拿 @State 存着这个对象（不是 @StateObject：它不发布任何东西）。
@MainActor
final class GridMemo {
    /// 决定网格里有哪些照片、什么顺序的视图选项。
    struct ViewKey: Hashable {
        var byGroup: Bool
        var showSingles: Bool
        var pendingOnly: Bool
        var sortByScore: Bool
        var expanded: Set<Int>
    }

    struct NavKey: Hashable {
        var view: ViewKey
        var layout: GridLayoutCache.Key
    }

    /// 网格里的一行：滚动定位的目标 id、每格的中点。
    struct NavRow {
        let id: String
        let cells: [JustifiedRows.Cell]
    }

    private(set) var revision = 0
    private weak var store: BatchStore?
    private var watching: AnyCancellable?
    private var values: [String: (revision: Int, key: AnyHashable, value: Any)] = [:]
    /// 分行结果。
    let layout = GridLayoutCache()
    /// 后台正在读整场的宽高比；读的时候又有人要（换了场次）。
    var warming = false
    var warmAgain = false

    func attach(_ store: BatchStore) {
        guard self.store !== store else { return }
        self.store = store
        revision += 1
        watching = store.objectWillChange.sink { [weak self] _ in self?.revision += 1 }
    }

    /// 记着的值：revision 和 key 都没变就是上次那份，否则现算。
    func value<T>(_ name: String, key: AnyHashable = 0, _ compute: () -> T) -> T {
        if let hit = values[name], hit.revision == revision, hit.key == key, let value = hit.value as? T { return value }
        let value = compute()
        values[name] = (revision, key, value)
        return value
    }
}

// MARK: - 右栏：判废线 / 分组 / 视图与提醒 + VLM

/// 右栏单独一个视图，只看 store（优化分析 NP4）：以前是批量页的一个属性，网格里每挪一下焦点、点选一张照片，三张直方图、
/// 三根滑杆跟着整页一起重算。Everything else lives in the top bar / export menu; explanations live in .help tooltips.
private struct BatchControlPanel: View {
    @ObservedObject var store: BatchStore

    /// 「同一场最大间隔」滑杆 + 按快门节奏直方图。
    ///
    /// 这是整个分组的主刻度：之前分组靠 phash 汉明距离≤10 把"同一场"切碎成
    /// 一对一对（photot 实测最大组只有 2 张），堆栈界面因此根本没东西可堆。
    /// 现在按拍摄时间切场，间隔交给用户拧 —— 宴会抓拍和影棚摆拍的节奏差一个
    /// 数量级，没有哪个固定值是对的。
    @ViewBuilder
    private var takeGapRow: some View {
        let stats = store.takeStats
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("同一场最大间隔").font(.callout)
                Spacer()
                Text("\(stats.takes) 场多张").font(.caption).monospacedDigit()
                    .foregroundStyle(AppPalette.secondary)
                Text(String(format: "%.0f 秒", store.takeGapSec)).font(.callout).monospacedDigit()
                    .foregroundStyle(AppPalette.secondary)
            }
            MetricHistogram(
                bins: store.captureGapBins,
                range: BatchStore.captureGapHistRange,
                threshold: store.takeGapSec,
                killBelow: true,
                sqrtScale: true,
                markColor: AppPalette.pick
            )
            Slider(value: $store.takeGapSec, in: 1...60, step: 1)
                .accessibilityLabel("同一场最大间隔")
                .accessibilityValue("\(Int(store.takeGapSec)) 秒")
            Text("绿色 = 会并进同一场的间隔。只改怎么分堆，不改任何判决。")
                .hintText()
        }
        .help("相邻两张间隔超过这个秒数就算换了一场。直方图是本场拍摄的按快门节奏分布," +
              "白线就是当前这条线。双机位按机身各切各的 —— 两台机器同一秒各拍一张是" +
              "两个角度,不是重复。")
    }

    /// 连拍去重开关。分组本来只用来"提名"最佳的那张，组内其余照片原封不动留在
    /// 可用里 —— 一组 8 张全清晰全睁眼时等于没去重。这是规则，不写 overrides：
    /// 关掉开关整组立刻全部回来。
    @ViewBuilder
    private var burstDedupeRow: some View {
        let stats = store.burstGroupStats
        VStack(alignment: .leading, spacing: 2) {
            Toggle("近似重复只留最佳 (\(store.reasonCounts["连拍重复"] ?? 0))",
                   isOn: $store.rejectBurstDuplicates)
                .font(.caption)
                .help("只作用在「几乎同一张」这一层（2 秒内、画面几乎一模一样），不是整场。" +
                      "场里人在动、表情在变，哪张好是审美判断，交给你在堆栈里勾选。" +
                      "这是可随时关掉的规则，不会覆盖你手动改判过的照片。" +
                      "开关每场各记各的：只改这一场，别的场次不跟着变。" +
                      "本场共 \(stats.groups) 组近似重复、\(stats.photos) 张候选")
                .disabled(stats.groups == 0)
            Text(stats.groups > 0
                 ? "\(stats.groups) 组近似重复 · \(stats.photos) 张（和上面的「场」是两层）· 开关只改这一场"
                 : "本场没有近似重复的照片")
                .hintText()
        }
    }

    var body: some View {
        BatchPerf.body("右栏")
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 以前一张「筛选严格度」卡里混着判废线、分堆间隔、近似重复、只看临界、每章最少保留五类东西，一半不是严格度
                // （UX-09）：拆成三张，只改分组和标题、不加说明字（说明照旧在悬停提示里，11-10 U7 的方向）。滑杆的先后没动。
                GroupBox("判废线") {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("预设", selection: Binding(
                            get: { store.currentPreset },
                            set: { if let p = $0 { store.applyPreset(p) } }
                        )) {
                            ForEach(BatchStore.CullPreset.allCases, id: \.self) { p in
                                Text(p.rawValue).tag(BatchStore.CullPreset?.some(p))
                            }
                            Text("自定义").tag(BatchStore.CullPreset?.none)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .help(BatchStore.CullPreset.allCases.map(\.focusHelp).joined(separator: "\n"))

                        let reasonCounts = store.reasonCounts
                        thresholdSlider(
                            label: "对焦下限",
                            value: String(format: "%.0f", store.focusThreshold),
                            killCount: reasonCounts["虚焦"] ?? 0,
                            slider: Slider(value: $store.focusThreshold, in: BatchStore.focusRange, step: 5),
                            help: "眼睛那一块对没对上焦（清晰比，不受明暗、景别、照片大小影响），低于此值判为虚焦 → 废片。" +
                                  "清楚的照片约 80–110。直方图 = 本场分布，红色 = 会被此线淘汰",
                            histogram: MetricHistogram(
                                bins: store.focusBins,
                                range: BatchStore.focusHistRange,
                                threshold: store.focusThreshold,
                                killBelow: true
                            )
                        )
                        thresholdSlider(
                            label: "曝光裁切上限",
                            value: String(format: "%.1f%%", store.exposureThreshold * 100),
                            killCount: reasonCounts["曝光裁切"] ?? 0,
                            slider: Slider(value: $store.exposureThreshold, in: 0.005...0.5),
                            help: "死白/死黑像素占比超过此值 → 废片。直方图为开方刻度 (大多数照片裁切接近 0)",
                            histogram: MetricHistogram(
                                bins: store.exposureBins,
                                range: BatchStore.exposureHistRange,
                                threshold: store.exposureThreshold,
                                killBelow: false,
                                sqrtScale: true
                            )
                        )
                        thresholdSlider(
                            label: "人脸质量下限",
                            value: store.faceQualityThreshold > 0
                                ? String(format: "%.2f", store.faceQualityThreshold) : "关闭",
                            killCount: reasonCounts["人脸质量低"] ?? 0,
                            slider: Slider(value: $store.faceQualityThreshold, in: 0...1),
                            help: "特写脸的质量下限;小脸按景别自动放宽，连拍组内改为组内相对比较 (不看此线)。直方图只画单张照片的分布。拉到 0 关闭",
                            histogram: MetricHistogram(
                                // Only photos the absolute line actually
                                // applies to; burst frames are judged
                                // group-relative and were misleading here.
                                bins: store.faceQualityBins,
                                range: BatchStore.faceQualityHistRange,
                                threshold: store.faceQualityThreshold,
                                killBelow: true
                            )
                        )
                        // 说的是上面三根滑杆：以前隔着分组、筛选、提醒排在整张卡最底下。
                        Text("拖动实时生效 · 红字 = 该项当前淘汰数")
                            .hintText()
                    }
                    .padding(6)
                }

                // 只改怎么分堆（和近似重复只留最佳这条规则），不改判废线。
                GroupBox("分组") {
                    VStack(alignment: .leading, spacing: 12) {
                        takeGapRow
                        burstDedupeRow
                    }
                    .padding(6)
                }

                // 只改看哪些、提醒什么，不改任何判决。
                GroupBox("视图与提醒") {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle("只看临界照片 (\(store.borderlineCount))", isOn: $store.borderlineFilter)
                            .font(.caption)
                            .help("任一阈值 ±15% 区间内的照片 — 调完滑杆先过一眼刀口上的这些，误杀都藏在这里")
                        Stepper("每章节最少保留 \(store.minKeepersPerChapter == 0 ? "—" : "\(store.minKeepersPerChapter) 张") · 所有场次",
                                value: $store.minKeepersPerChapter, in: 0...50)
                            .font(.caption)
                            .help("某个章节（仪式/晚宴…）留下的张数低于这个数就在状态栏和时间轴上提醒。0 = 只在整章全灭时提醒。" +
                                  "所有场次通用（只管提醒，不改任何判决）")
                    }
                    .padding(6)
                }

                GroupBox("本地模型（可选）") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("MiniCPM-V 4.6").font(.callout)
                            Spacer()
                            Button("启动服务") { store.startVLMServer() }
                                .controlSize(.small)
                                .help("在本机启动看图模型 MiniCPM-V 4.6（经 Ollama；没装的先装 Ollama.app，再在终端里 ollama pull \(BatchStore.ollamaModel)）")
                        }
                        HStack(spacing: 8) {
                            Button("复审废片 (\(store.autoRejectCount))") { store.runAppealOnRejects() }
                                .disabled(store.autoRejectCount == 0 || store.isRunning)
                                .help("给自动淘汰的照片一个平反机会：按各自的淘汰原因定向复查 (虚焦→主体清晰吗;闭眼→是否眯眼笑;曝光→是否刻意剪影/逆光)。洗清罪名的照片自动回到可用并带“平反”徽章;人工改判过的不复审")
                            Button("精审幸存照片") { store.runVLMOnSurvivors() }
                                .disabled(store.items.isEmpty || store.isRunning)
                                .help("可选:给未淘汰照片打表情分(连拍组挑精选用)并检查构图(抢镜/切肢仅作提示徽章)")
                        }
                    }
                    .padding(6)
                }
            }
            .padding(12)
        }
        .background(AppPalette.panel)
    }

    /// One threshold row: name + live value + kill count on top, the shoot's
    /// metric distribution behind the slider, docs in tooltip.
    private func thresholdSlider(label: String, value: String, killCount: Int,
                                 slider: Slider<EmptyView, EmptyView>, help: String,
                                 histogram: MetricHistogram) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label).font(.callout)
                Spacer()
                if killCount > 0 {
                    Text("淘汰 \(killCount)").font(.caption).monospacedDigit()
                        .foregroundStyle(AppPalette.reject)
                }
                Text(value).font(.callout).monospacedDigit().foregroundStyle(AppPalette.secondary)
            }
            histogram
            // 读屏软件念「对焦下限，60」，不是一根没名字的滑杆（UX-12）。--ax-dump 读的是 AppKit 滑杆的 cell
            // （CustomMarkedSliderCell），没接辅助功能客户端时看不到 SwiftUI 给的名字，照旧打印没名字 —— 这一条要用 VoiceOver /
            // 辅助功能检查器在真 app 里看（手点清单）。
            slider
                .accessibilityLabel(label)
                .accessibilityValue(killCount > 0 ? "\(value)，淘汰 \(killCount) 张" : value)
        }
        .help(help)
    }
}

// MARK: - 网格的一格

/// 网格里的一格：缩略图 + 角标 + 文件名，外面包着悬停判决条（CellHoverBar）。按值比（Equatable；闭包、viewport 不比值）：
/// 按一下 ← → 只有焦点换了的两格重算 body，按数字键只有改了的那几格。以前格子是批量页的一个函数、外面包着带闭包的
/// CellHoverBar，批量页 body 一跑（焦点一换就是一次），看得见的格子全部重算：1440×900 一屏 35 格，5K 全屏最小缩略图
/// 229 格（优化分析 NP4，--batch-ui --perf grid 量的）。格子上画的东西都得从这里的字段来：漏了一样，那样东西变了格子
/// 不会跟着变。
private struct GridCell: View, Equatable {
    /// 格子上的操作（批量页给）：按下去那一刻才读 store 和焦点，所以不参与比较。
    struct Actions {
        let open: (String) -> Void
        let click: (String) -> Void
        let set: (String, Verdict) -> Void
        let keepOnly: (String) -> Void
        /// 右键菜单（GP-07）：建菜单的闭包、现在的选中都在它里面（批量页 body 每次抄进去），见 GridMenuState。
        let menuState: GridMenuState
    }

    /// 右键菜单的壳：.contextMenu 的闭包在格子 body 里当场执行，菜单内容要是直接写在那里，每格每次重算都要把整份菜单
    /// （选中几张、能打开的 app）现算一遍。包一层视图，里面的 body 只在菜单要画的时候才跑（--perf grid 的「右键菜单」一列）。
    /// 弹过一次以后 SwiftUI 留着这份内容，格子不重算就不再建 —— 别的照片选上了，这一格的菜单头还写着上次的。
    /// 所以盯着 GridMenuState：选中的张数一变，弹过的菜单重建；没弹过的格子根本没订阅，不花钱。
    private struct CellMenu: View {
        let id: String
        @ObservedObject var state: GridMenuState

        var body: some View {
            let _ = BatchPerf.body("右键菜单")
            let _ = state.version
            state.build?(id, state.selected) ?? AnyView(EmptyView())
        }
    }

    let item: BatchItem
    /// 预览图的代数（ThumbCache.generation）：重新分析重写了这张的预览，代数加一、格子跟着重算，缩略图按新键重解
    /// —— 照片的数值碰巧一样也得换图（分析收尾只清重写了的那几张，NP3）。
    let thumbGeneration: Int
    let color: Color
    let groupSize: Int
    /// 这一格的宽、高：照片按自己的比例排满一行（JustifiedRows），格子就是照片那么大。
    let width: CGFloat
    let height: CGFloat
    /// 全景、长条：排版时比例被夹过，格子里整图显示（上下或左右留边），不裁。
    let letterbox: Bool
    let isSelected: Bool
    let isFocused: Bool
    /// 本场评分第几（store.takeRank），人工改判，客户选中和客户备注。
    let rank: Int?
    let manual: Bool
    let client: Bool
    let note: String?
    /// 悬停条上给不给「只留这张」：分组视图里多张连拍的那一行、它又不是唯一留下的那张。
    let keepOnly: Bool
    /// 缩略图窄：悬停条上「只留这张」单独一行（CellHoverBar.compact）。
    let compact: Bool
    /// 角标里带不带精选的绿星（按分组时带）。
    let showPick: Bool
    let viewport: GridViewport
    let actions: Actions

    /// 分三段比：一长串 && 在 CI 的 Xcode 16 上类型检查会慢。
    static func == (a: GridCell, b: GridCell) -> Bool {
        let photo: Bool = a.item == b.item && a.thumbGeneration == b.thumbGeneration && a.color == b.color
            && a.groupSize == b.groupSize && a.width == b.width && a.height == b.height && a.letterbox == b.letterbox
        let state: Bool = a.isSelected == b.isSelected && a.isFocused == b.isFocused && a.rank == b.rank && a.manual == b.manual
        let rest: Bool = a.client == b.client && a.note == b.note && a.keepOnly == b.keepOnly && a.compact == b.compact
            && a.showPick == b.showPick
        return photo && state && rest && a.viewport === b.viewport
    }

    var body: some View {
        let _ = BatchPerf.body("格子")
        CellHoverBar(id: item.id, verdict: item.verdict,
                     keepOnly: keepOnly ? { [actions, id = item.id] in actions.keepOnly(id) } : nil,
                     compact: compact, narrow: width < 84,
                     onSet: { [actions, id = item.id] v in actions.set(id, v) }) {
            cell
        }
    }

    private var cell: some View {
        VStack(spacing: 3) {
            // 格子就是照片那么大（按比例排满一行，JustifiedRows）。以前是方格里整图 fit：竖片只占格子四成宽，两边是灰底。
            ThumbnailView(path: item.previewPath, fit: letterbox)
                .frame(width: width, height: height)
                .background(Color(white: 0.10))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                // 焦点和选中分开：以前都是 3px accent，⌘多选之后分不清焦点在哪，
                // 而数字键在没有选中时判的正是焦点那张。选中 = 贴着照片边的选中框（点缀色 + 两侧 keyline）+ 左上 ✓，
                // 焦点 = 照片外面一圈细框（画在放照片的底上，主题保证 ≥ 3:1），两者可以同时出现。
                // 以前焦点也贴着照片边、写死白：纯黑 / 灰卡的点缀色本身是白，选中和焦点同色同位置分不开（TA-05）；
                // 相纸的浅底上白框看不见（TA-03）。
                .overlay {
                    if isSelected {
                        SelectionRing(shape: RoundedRectangle(cornerRadius: 4))
                    }
                    if isFocused {
                        RoundedRectangle(cornerRadius: 5.5).inset(by: -2.5)
                            .stroke(AppPalette.focus, lineWidth: 2)
                    }
                }
                // 右上一条：状态（场内名次 · 手判 · 客户 · 精选）。名次和同场张数并成「1/10」一样东西（以前是「#1 ★ ×10」
                // 三样挤一个胶囊，一场 10 张的每张都挂一个 ×10）；没有名次的才写 ×N。精选的绿星只在按分组时带。
                .overlay(alignment: .topTrailing) {
                    let star: Bool = showPick && item.verdict == .pick
                    let hasStatus: Bool = rank != nil || manual || client || star || groupSize > 1
                    if hasStatus {
                        HStack(spacing: 4) {
                            if let rank {
                                Text(groupSize > 1 ? "\(rank)/\(groupSize)" : "#\(rank)").font(.caption2).bold().monospacedDigit()
                                    .foregroundStyle(rank == 1 ? Color.white : Color.white.opacity(0.6))
                            } else if groupSize > 1 {
                                Text("×\(groupSize)").font(.caption2).bold().foregroundStyle(Color.white.opacity(0.6))
                            }
                            // 黑胶囊里的字和图标都要写颜色：不写就跟着外观走，相纸下是黑手压在黑胶囊上（TA-07）。
                            if manual {
                                Image(systemName: "hand.raised.fill").font(.caption2).foregroundStyle(OnPhotoPalette.secondaryText)
                            }
                            // 客户选中：紫心（和确认表上客户点的那颗、XMP 的紫色标同一个颜色）。
                            if client { Image(systemName: "heart.fill").font(.caption2).foregroundStyle(OnPhotoPalette.client) }
                            if star {
                                Image(systemName: "star.fill").font(.caption2).foregroundStyle(Verdict.pick.onPhotoColor)
                            }
                        }
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(4)
                        .help(BatchView.statusHelp(rank: rank, manual: manual, client: client,
                                                   pick: item.verdict == .pick, groupSize: groupSize, note: note))
                    }
                }
                // 左下一条：信息（淘汰理由 · VLM 平反 · 慢门 · 水平 · 合影睁眼）。
                .overlay(alignment: .bottomLeading) {
                    let closed = item.faces.count >= 2 ? item.faces.filter { $0.eyeClosed == true }.count : -1
                    let hasInfo = !item.rejectReasons.isEmpty || !item.vlmRescued.isEmpty
                        || item.slowShutter || item.tilted || closed >= 0
                    if hasInfo {
                        HStack(spacing: 4) {
                            ForEach(item.rejectReasons, id: \.self) { reason in
                                Image(systemName: BatchView.reasonIcon(reason)).font(.caption2).foregroundStyle(OnPhotoPalette.reject)
                            }
                            // 黑底胶囊压在照片上：用 OnPhotoPalette（相纸压深过的 AppPalette.pick 在黑底上看不清）。
                            if !item.vlmRescued.isEmpty {
                                Image(systemName: "checkmark.seal.fill").font(.caption2).foregroundStyle(OnPhotoPalette.pick)
                            }
                            if item.slowShutter { Image(systemName: "tortoise.fill").font(.caption2).foregroundStyle(OnPhotoPalette.caution) }
                            if item.tilted { Image(systemName: "level").font(.caption2).foregroundStyle(OnPhotoPalette.caution) }
                            if closed >= 0 {
                                HStack(spacing: 1) {
                                    Image(systemName: closed > 0 ? "eye.slash" : "eye").font(.caption2)
                                    Text("\(item.faces.count - closed)/\(item.faces.count)").font(.caption2).monospacedDigit()
                                }
                                .foregroundStyle(closed > 0 ? OnPhotoPalette.reject : OnPhotoPalette.pick)
                            }
                        }
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(4)
                        .help(BatchView.infoHelp(item, closed: closed))
                    }
                }
                .overlay(alignment: .topLeading) {
                    if isSelected {
                        SelectionCheckmark()
                            .padding(4)
                    }
                }
            HStack(spacing: 4) {
                Image(systemName: item.verdict.symbol)
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(color)
                    .frame(width: 9)
                    // 改判的「变了」反馈只剩这一小块（PI-01，AppMotion）：格子、行不再跟着挪位动画。减少动态效果开着也不做
                    // （不用 @Environment(\.accessibilityReduceMotion)：格子带上环境依赖，release 315 张按方向键每下多约 0.4 百万条指令，实测）。
                    .animation(AppMotion.animation(AppMotion.verdictFade), value: item.verdict)
                Text(item.id).font(.caption2).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(AppPalette.secondary)
                // 只有高感（ISO 3200 起，值得批量降噪的那些）才写：以前每张都挂一个「ISO 500」。
                if let iso = item.exif?.iso, iso >= 3200 {
                    Text("ISO \(iso)").font(.caption2).monospacedDigit().lineLimit(1)
                        .foregroundStyle(AppPalette.warning)
                        .layoutPriority(1)
                }
                Spacer(minLength: 0)
            }
            .frame(width: width, alignment: .leading)
        }
        .contentShape(Rectangle())
        // 读屏软件：一格念成一句「DSCF7208，精选，本场第 1 名（共 10 张）」（UX-12），不再是一串没名字的图和角标。
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(BatchView.cellAccessibilityName(id: item.id, verdict: item.verdict,
                                                            reasons: item.rejectReasons.map(BatchStore.reasonLabel),
                                                            rank: rank, groupSize: groupSize, manual: manual, client: client))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        // 右键：改判、看单张、审片、访达、用…打开、复制文件名、拼图（GP-07 / UX-02）。在选中里就对选中的全部。
        .contextMenu { CellMenu(id: item.id, state: actions.menuState) }
        // 时间轴的「你在这」：只记出现/消失，不在这里读任何会触发重绘的状态。
        .onAppear { viewport.appeared(item.id, chapter: BatchStore.timelineChapter(of: item)) }
        .onDisappear {
            viewport.disappeared(item.id)
            GridHover.gone(item.id)  // 滚出去的格子不一定先报「指针离开」：别让拖出认成它
        }
        .onChange(of: BatchStore.timelineChapter(of: item)) { _, chapter in viewport.update(item.id, chapter: chapter) }
        // gesture + simultaneousGesture instead of two onTapGestures: the latter
        // makes SwiftUI hold every single click ~300ms to rule out a double —
        // that was the visible lag on selection. Simultaneous recognition fires
        // the single click instantly; during a double-click the first click just
        // sets focus (harmless) and the second opens the inspector.
        // 双击的第二下不再算一次单击：⌘ 双击不会选上又取消；点完悬停按钮照片挪了位，手快补的
        // 第二下落在新补上来的照片上，也不会把焦点和多选带走。
        .gesture(TapGesture(count: 2).onEnded { actions.open(item.id) })
        .simultaneousGesture(TapGesture().onEnded {
            guard !ClickGuard.isRepeatClick else { return }
            actions.click(item.id)
        })
    }
}

// MARK: - 缩略图悬停：快捷判决（Lightroom 网格格子上可点的旗标那种）

/// 鼠标停在缩略图上，图下沿露出一小条：★ 精选 / ● 可用 / ✕ 废片（现在是哪个亮哪个），多张连拍的行里
/// 再加「只留这张」。只用鼠标的人不用先 ⌘ 选再去顶上的批量栏，也不用记 1/2/3。
/// 包在格子**外面**：按钮是格子点击手势的兄弟而不是子孙，点按钮不会顺带触发「选中这张」；
/// 悬停挂在叠加层之后（把按钮也包进去），不然指针移到按钮上算「离开」，按钮一闪一闪。
private struct CellHoverBar<Content: View>: View {
    let id: String
    let verdict: Verdict
    /// 多张连拍、而且它还不是唯一留下的那张时才有。
    let keepOnly: (() -> Void)?
    /// 缩略图窄（< 150pt）：「只留这张」单独一行放在上面。一行放不下时整条比格子宽，✕ 伸到隔壁格子
    /// 底下，鼠标一过去悬停就没了，根本点不到（审查发现）。
    var compact = false
    /// 格子很窄（最小一档的竖片）：三个判决按钮收窄，整条不伸出格子。
    var narrow = false
    let onSet: (Verdict) -> Void
    @ViewBuilder let content: () -> Content
    @State private var hovering = false

    /// 只认单击：点完 ✕ 这张会跳去废片区、「只留这张」会让整场叠起来，后面的照片立刻补到指针底下 ——
    /// 手快连点两下，第二下就落在别的照片上了（`ClickGuard`）。
    static var isSingleClick: Bool { !ClickGuard.isRepeatClick }

    var body: some View {
        let _ = BatchPerf.body("悬停条")
        content()
            .overlay(alignment: .bottom) {
                if hovering || id == SnapshotPreview.hoverID {
                    bar
                        .padding(3)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .fixedSize()
                        .padding(.bottom, 22)
                }
            }
            .onHover { inside in
                hovering = inside
                GridHover.hover(id, inside)  // 拖出靠它认按下去的是哪一格（GridDragOut.swift）
            }
    }

    @ViewBuilder private var bar: some View {
        if compact, let keepOnly {
            VStack(spacing: 3) {
                keepButton(keepOnly)
                verdictButtons
            }
        } else {
            HStack(spacing: 3) {
                if let keepOnly { keepButton(keepOnly) }
                verdictButtons
            }
        }
    }

    private func keepButton(_ action: @escaping () -> Void) -> some View {
        Button { if Self.isSingleClick { action() } } label: {
            Text("只留这张").font(.caption2.bold())
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Verdict.pick.color.opacity(0.92), in: Capsule())
                .foregroundStyle(AppPalette.onVerdict)
        }
        .buttonStyle(.plain)
        .help("这张留下（精选），本场其余设为废片。整场一次改判，⌘Z 撤销")
    }

    private var verdictButtons: some View {
        HStack(spacing: 3) {
            ForEach([Verdict.pick, .usable, .reject], id: \.self) { v in
                let on = v == verdict
                Button { if Self.isSingleClick { onSet(v) } } label: {
                    Image(systemName: v.symbol)
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: narrow ? 17 : 22, height: 18)
                        .background(on ? v.onPhotoColor.opacity(0.9) : Color.clear, in: Capsule())
                        .foregroundStyle(on ? Color.white : v.onPhotoColor)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(v.rawValue + "（只改这一张）")
            }
        }
    }
}

// MARK: - Cached async thumbnail

/// Grid cells used to decode the full preview JPEG synchronously in `body` on
/// every appearance — scrolling a few hundred photos stuttered. Decode a small
/// thumbnail off the main thread once and cache it.
enum ThumbCache {
    /// 网格那几档（512 的格子、256 的胶片条和拼图托盘、128 的水印页列表）。按字节限，不按张数：一个 count limit
    /// 挡不住大图把它撑到好几 GB。约物理内存的 8%（8GB Air → 640MB，16GB → 1.28GB，封顶 1.6GB）。
    /// 以前审片 / 检视器 / 连拍挑选的 1024 预览也塞在这里（10%，封顶 2GB）：审几百张以后网格那几百张 512 被挤掉，回网格时
    /// 灰一下、整屏重解（优化分析 NP7）。现在 1024 那一档进 `previews`，两个加起来还是 10.5% / 封顶 2GB，内存上限基本不涨。
    static let physicalMemory = Int(ProcessInfo.processInfo.physicalMemory)
    static func budget(fraction: Double, cap: Int) -> Int {
        min(cap, Int(Double(physicalMemory) * fraction))
    }

    static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.totalCostLimit = budget(fraction: 0.08, cap: 1_600_000_000)
        return c
    }()

    /// 预览原尺寸（1024）及以上那一档：审片 / 检视器大图先上的那张、连拍挑选大组的格子和预取、人脸小图的来源、标注页的大图。
    /// 一张约 3 MB，物理内存的 2.5%（8GB → 200MB ≈ 70 张，封顶 400MB）：够翻页前后、一组连拍用。
    static let previews: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.totalCostLimit = budget(fraction: 0.025, cap: 400_000_000)
        return c
    }()

    /// 这一档放哪个缓存：≥ 预览原尺寸（1024）的进 previews，网格那几档进 cache。读写都按它分，键还是同一个 key()。
    static func storage(for maxPixel: Int) -> NSCache<NSString, NSImage> {
        maxPixel >= ImageLoader.previewMaxPixel ? previews : cache
    }

    /// 缓存里现成的（不解码、不读文件）。
    static func cached(_ path: String, _ maxPixel: Int) -> NSImage? {
        storage(for: maxPixel).object(forKey: key(path, maxPixel))
    }

    /// Re-analysis overwrites previews/<id>.jpg in place, so a purely
    /// path-keyed cache kept serving the old picture (new numbers, stale
    /// thumbnail) until relaunch. 每条路径带一个代数，进缓存键：分析收尾时只给真重写了预览的那几张
    /// （预览和原图两条路径）加一，它们的键和 ThumbnailView 的 `.task(id:)` 跟着变，看得见的格子只重解这几张。
    /// 以前是一个全局代数 + 四个缓存整份清空：重新分析一张都没重做、或者只新拷进 20 张，整个网格也全部重解、灰一下。
    private final class Generations: @unchecked Sendable {
        private let lock = NSLock()
        private var byPath: [String: Int] = [:]

        func of(_ path: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            return byPath[path] ?? 0
        }

        func bump(_ paths: [String]) {
            lock.lock(); defer { lock.unlock() }
            for p in Set(paths) { byPath[p, default: 0] += 1 }
        }
    }
    private static let generations = Generations()

    /// 这条路径现在的代数（缓存键用；后台线程上也能查）。
    static func generation(of path: String) -> Int { generations.of(path) }

    /// 这些照片的预览图 / 原图换过了：它们的键全部作废（旧的那份留在 NSCache 里，按内存上限自己挤掉），
    /// 原图那两个按路径存的缓存（100% 原图、人脸小图）直接拿掉，读过的文件头也忘掉。别的照片一个不动。
    @MainActor
    static func invalidate(paths: [String]) {
        guard !paths.isEmpty else { return }
        generations.bump(paths)
        for path in paths {
            FullResCache.cache.removeObject(forKey: path as NSString)
            FaceStripCache.cache.removeObject(forKey: path as NSString)
        }
        FitCache.forgetHeaders(paths)
        PhotoAspect.forget(paths)
    }

    /// `suffix` 加在路径后面（锐化成品的 "#sharp"），代数照样按原路径算。
    static func key(_ path: String, _ maxPixel: Int, suffix: String = "") -> NSString {
        "\(generation(of: path))|\(maxPixel)|\(path)\(suffix)" as NSString
    }

    static func load(path: String, maxPixel: Int = 512) -> NSImage? {
        let cacheKey = key(path, maxPixel)
        let store = storage(for: maxPixel)
        if let hit = store.object(forKey: cacheKey) { return hit }
        guard let image = decode(path: path, maxPixel: maxPixel) else { return nil }
        store.setObject(image, forKey: cacheKey, cost: Int(image.size.width * image.size.height * 4))
        return image
    }

    /// 纯解码，不进缓存 —— 大图那条线用自己的 FitCache，别把网格缩略图挤出去。
    /// `embeddedMinEdge`：RAW 内嵌的 JPEG 至少要多大才用（长边，像素）；nil = min(2000, maxPixel / 2)，大图那条线一直用的门槛。
    /// `embeddedAspect`：内嵌 JPEG 的宽高比要和它差 2% 以内才用（人脸小图按分析预览的画面裁，见 FaceStripCache.source）。
    static func decode(path: String, maxPixel: Int, embeddedMinEdge: Int? = nil, embeddedAspect: CGFloat? = nil) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        // RAW-only 场次的适应视图：先试相机内嵌的 JPEG 预览（相机自己锐化过，
        // 解码只要几十毫秒），够大才用；不够大（很多 RAW 只嵌了 160px 缩略图）
        // 就走下面的完整 demosaic。Photo Mechanic / LR 的"嵌入式预览"就是这么干的。
        // 代价：适应视图（相机渲染）和 100%（Apple 的 RAW 渲染）色彩/反差会略有不同。
        let ext = (path as NSString).pathExtension.lowercased()
        if maxPixel >= 2000, ImageLoader.rawExtensions.contains(ext),
           let embedded = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
               kCGImageSourceThumbnailMaxPixelSize: maxPixel,
               kCGImageSourceCreateThumbnailWithTransform: true,
           ] as CFDictionary),
           max(embedded.width, embedded.height) >= (embeddedMinEdge ?? min(2000, maxPixel / 2)),
           FaceStripCache.sameAspect(CGSize(width: embedded.width, height: embedded.height), embeddedAspect) {
            return NSImage(cgImage: embedded, size: NSSize(width: embedded.width, height: embedded.height))
        }
        // 按 EXIF 方向转正（UprightDecode：和 ImageIO 带 WithTransform 逐字节一样，竖拍解到正好一半时省掉逐像素的转）。
        // 以前只喂已经转正的预览图，没这个键也没事。SharpImageView 现在直接喂
        // 相机原文件（带 EXIF 方向），不转的话竖拍先正着出预览、再横着换上
        // 清晰版，分析框还画错轴。对预览图是无操作。
        guard let cg = UprightDecode.thumbnail(source, url: URL(fileURLWithPath: path), maxPixel: maxPixel) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

struct ThumbnailView: View {
    let path: String
    var maxPixel: Int = 512
    var fit: Bool = false
    @State private var image: NSImage?

    var body: some View {
        BatchPerf.body("缩略图")
        // Read the cache synchronously in body: a cell scrolled back into view
        // is a fresh struct with nil @State, and waiting for `.task` to copy
        // the cached image over showed a gray flash on every scroll-back.
        let shown = image ?? ThumbCache.cached(path, maxPixel)
        return Group {
            if let shown {
                Image(nsImage: shown).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
            } else {
                Rectangle().fill(.gray.opacity(0.2))
            }
        }
        .task(id: ThumbCache.key(path, maxPixel)) {
            if let cached = ThumbCache.cached(path, maxPixel) {
                image = cached
                return
            }
            // Tiny debounce so fast scrolling cancels cells before their decode
            // even starts — otherwise a fling through 500 photos queues 500
            // wasted JPEG decodes behind the ones actually on screen.
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            let p = path
            let px = maxPixel
            let loaded = await Task.detached(priority: .utility) { LiveBox(ThumbCache.load(path: p, maxPixel: px)) }.value
            guard !Task.isCancelled else { return }
            image = loaded.value
        }
    }
}

// MARK: - 大图专用缓存

/// 检视器 / 审片 / 对比的大图解码（长边 3000–4096，~25–45MB/张，尺寸见 decodeSize）和锐化成品（~17MB/张）。
/// 以前和网格缩略图塞同一个 ThumbCache：检视器里翻 20 张就是 1.2GB，回到网格全灰重解。
/// 这里只留翻页前后够用的几张，网格那边不受影响。
enum FitCache {
    static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 12
        c.totalCostLimit = ThumbCache.budget(fraction: 0.05, cap: 800_000_000)
        return c
    }()

    // MARK: 解码尺寸

    /// 原图的文件头：转正后的宽高、是不是 JPEG（只有 JPEG 有 DCT 缩放「解一半」的快路）。
    struct Header: Equatable {
        let width: Int
        let height: Int
        let jpeg: Bool
        var longEdge: Int { max(width, height) }
    }

    /// 大图解多大（纯函数，`--ux-selftest` 直接测）。`display` = 取景区要的设备像素长边（SharpRenderer.bucket
    /// 分好的档）；目标 = min(4096, display)，原图长边的一半 ≥ 目标的 0.9 倍时直接要「一半」。
    ///
    /// ImageIO 解 JPEG 时，要的尺寸不超过原图长边的一半就按 DCT 只解一半，超过一半就只能整张解完再缩
    /// （交付导出那边实测过同一件事，DeliveryExport.swift 的 deliveryDownscale）。以前固定要 4096：24–40 MP
    /// 机身（长边 6000–7728，一半 3000–3864）都比 4096 小，每翻一页都整张解。7728×5152 的 JPEG（DSCF7207）
    /// 实测：要 4096 是 241 ms、峰值 386 MB；要一半（3864）92 ms、158 MB。要得比一半还小反而更慢（2560 = 解一半
    /// 再缩一遍，113 ms），所以够用就一律要一半、不跟着窗口再往下缩 —— 窗口拖大拖小也不用重新解。
    /// - 一半不够（6000 长边的机身在 5K 全屏上要 3584，3000 < 0.9 × 3584）：要 4096，和以前一样。反正要整张解，
    ///   要 4096 比要显示的档位稳：拖窗口每过一档不用再整张解一遍。
    /// - 一半超过 4096（61 MP 的 9504）：要 4096，ImageIO 照样解一半再缩，不比以前多占内存。
    /// - 读不到尺寸（original ≤ 0）：4096，老路。
    /// 代价：5K / 6K 全屏看 40 MP 的 JPEG 时解 3864 不是 4096（长边少约 6%），Lanczos 缩到屏幕时看不出来。
    static func decodeSize(original: Int, display: Int) -> Int {
        let cap = SharpImageView.fitMaxPixel
        guard original > 0 else { return cap }
        let target = min(cap, max(1, display))
        let half = original / 2
        // half ≥ 0.9 × target，按整数比。
        guard half * 10 >= target * 9 else { return cap }
        return min(half, cap)
    }

    /// 按文件头定：不是 JPEG 的（RAW、HEIC、TIFF）、读不出头的一律 4096，走老路 —— RAW 在 ThumbCache.decode
    /// 里按 maxPixel 决定用不用相机内嵌的 JPEG，尺寸一变可能掉进整幅 demosaic；HEIC 没有解一半的快路。
    static func decodeSize(header: Header?, display: Int) -> Int {
        guard let header, header.jpeg else { return SharpImageView.fitMaxPixel }
        return decodeSize(original: header.longEdge, display: display)
    }

    /// 最近一次量到的大图长边档位（设备像素；SharpImageView 量到尺寸时写）。预取按它定解码尺寸，
    /// 和翻到时那张大图要的是同一个缓存键。
    @MainActor static var displayEdge = 0

    /// 预取、还没量到尺寸的大图用的长边：量过就用量到的；一张都还没量过就按主屏幕整屏给 —— 宁大勿小，
    /// 小了的话 6000 长边的机身先按一半解、量到尺寸以后又整张解一遍。
    @MainActor static var expectedEdge: Int {
        if displayEdge > 0 { return displayEdge }
        let screen = NSScreen.main
        let size = screen?.frame.size ?? CGSize(width: 1440, height: 900)
        let scale = screen?.backingScaleFactor ?? 2
        return SharpRenderer.bucket(max(size.width, size.height) * scale)
    }

    /// 文件头和在解的任务两张表，一把锁：预取、大图、人脸小图都在后台线程上查。
    private final class Book: @unchecked Sendable {
        private let lock = NSLock()
        private var headers: [String: Header] = [:]
        /// 解好的图装在 LiveBox 里（NSImage 在 15.x SDK 里不是 Sendable，任务的结果要跨线程交出去）。
        private var running: [String: Task<LiveBox<NSImage?>, Never>] = [:]

        func header(_ path: String) -> Header? {
            lock.lock(); defer { lock.unlock() }
            return headers[path]
        }

        func setHeader(_ header: Header, for path: String) {
            lock.lock(); defer { lock.unlock() }
            headers[path] = header
        }

        func forgetHeaders(_ paths: [String]) {
            lock.lock(); defer { lock.unlock() }
            for p in paths { headers[p] = nil }
        }

        /// 这个键已经有人在解就交出那一份，没有才 `start` 一个（在锁里登记，start 出来的任务要等锁放了才能 finish）。
        func task(for key: String, start: () -> Task<LiveBox<NSImage?>, Never>) -> Task<LiveBox<NSImage?>, Never> {
            lock.lock(); defer { lock.unlock() }
            if let inFlight = running[key] { return inFlight }
            let made = start()
            running[key] = made
            return made
        }

        func finish(_ key: String) {
            lock.lock(); defer { lock.unlock() }
            running[key] = nil
        }
    }
    private static let book = Book()

    /// 读过的文件头（不读文件）。nil = 这张还没读过。
    static func cachedHeader(path: String) -> Header? { book.header(path) }

    /// 原图换过了（重新分析时文件改过）：下次重读文件头。
    static func forgetHeaders(_ paths: [String]) { book.forgetHeaders(paths) }

    /// 只读文件头（不解码），按路径记住，一张只读一次。读不出 = nil（按 4096 走老路，不记）。
    static func header(path: String) -> Header? {
        if let known = book.header(path) { return known }
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let size = WatermarkEngine.uprightSize(of: source) else { return nil }
        let type = CGImageSourceGetType(source) as String?
        let header = Header(width: size.width, height: size.height, jpeg: type == UTType.jpeg.identifier)
        book.setHeader(header, for: path)
        return header
    }

    /// 解码（进缓存）。同一个键已经有人在解（预取还没解完就翻到了、量到尺寸以后任务重进）就等那一份，
    /// 不另起一张 —— 一张 40 MP 整张解要 160 MB 临时内存。结果装在 LiveBox 里交回去（主线程上的大图也调它）。
    static func load(path: String, maxPixel: Int, priority: TaskPriority = .userInitiated) async -> LiveBox<NSImage?> {
        let cacheKey = ThumbCache.key(path, maxPixel)
        if let hit = cache.object(forKey: cacheKey) { return LiveBox(hit) }
        let name = cacheKey as String
        let task = book.task(for: name) {
            Task.detached(priority: priority) { () -> LiveBox<NSImage?> in
                let image = ThumbCache.decode(path: path, maxPixel: maxPixel)
                if let image {
                    cache.setObject(image, forKey: name as NSString,
                                    cost: Int(image.size.width * image.size.height * 4))
                }
                book.finish(name)
                return LiveBox(image)
            }
        }
        return await task.value
    }

    /// 翻页前把邻居先解好：和翻到时那张大图同一个尺寸、同一个键。`display` 在主线程上取好（expectedEdge）再传进来。
    /// `sharp`：顺手把锐化后的成品也按这个长边渲好（GPU 上几毫秒），翻到时直接换上成品、不用再等一拍。
    /// 只给和现在这张同样横竖比例的邻居渲：取景区一样大时比例一样、适应后的长边才一样，横竖不同的翻到时自己渲。
    static func prefetch(path: String, display: Int, sharp: (edge: Int, aspect: CGFloat)? = nil) async {
        let head = header(path: path)
        let size = decodeSize(header: head, display: display)
        guard let decoded = await load(path: path, maxPixel: size, priority: .utility).value,
              let sharp, let head, head.width > 0, head.height > 0 else { return }
        let aspect = CGFloat(head.width) / CGFloat(head.height)
        guard abs(aspect - sharp.aspect) <= sharp.aspect * 0.02 else { return }
        _ = sharpened(decoded, path: path, edge: sharp.edge)
    }

    /// 最近一次量到的大图宽高比（适应后的宽 / 高，和 displayEdge 一起写）。
    @MainActor static var displayAspect: CGFloat = 0

    /// 预取顺手渲成品用的 (长边, 宽高比)：还没有大图量过尺寸就不渲（不知道多大）。
    @MainActor static var prefetchSharp: (edge: Int, aspect: CGFloat)? {
        displayEdge > 0 && displayAspect > 0 ? (displayEdge, displayAspect) : nil
    }

    /// 锐化成品的键：(文件, 目标长边)。SharpImageView 和预取都按它存取。
    static func renderedKey(path: String, edge: Int) -> NSString {
        ThumbCache.key(path, edge, suffix: "#sharp")
    }

    /// 锐化成品（Lanczos 缩到 edge + 屏幕输出锐化，进缓存）。已经有了就直接给。
    static func sharpened(_ decoded: NSImage, path: String, edge: Int) -> NSImage? {
        let key = renderedKey(path: path, edge: edge)
        if let hit = cache.object(forKey: key) { return hit }
        guard let out = SharpRenderer.render(decoded, longEdge: edge) else { return nil }
        cache.setObject(out, forKey: key, cost: Int(out.size.width * out.size.height * 4))
        return out
    }

    /// 这张已经解好的大图（不解码、不读文件）。JPEG 只可能解成两种尺寸（一半或 4096，见 decodeSize），
    /// 两个键都看一眼，不用知道取景区多大。
    static func cachedDecode(path: String) -> NSImage? {
        let cap = SharpImageView.fitMaxPixel
        if let header = book.header(path), header.jpeg, header.longEdge / 2 < cap,
           let half = cache.object(forKey: ThumbCache.key(path, header.longEdge / 2)) {
            return half
        }
        return cache.object(forKey: ThumbCache.key(path, cap))
    }
}

// MARK: - Progressive fit view (检视器 / 审片 / 对比的大图)

// SharpRenderer（Lanczos + 屏幕输出锐化）挪到了 DeliveryExport.swift：交付导出缩小时也走它。

/// 适应窗口的大图，三段渐进：1024 预览秒出 → 大图解码（≤ 4096，JPEG 多半是原图的一半，见
/// FitCache.decodeSize）→ 按取景区设备像素 Lanczos+锐化的成品换上。翻页时预取的是中间那张解码，成品在 GPU 上几毫秒。
///
/// 以前三处大图全是 `ThumbnailView(previewPath, maxPixel: 1600)` —— 但预览文件
/// 本身只有 1024px（previewMaxPixel），Retina 27" 上的大图面板 ~2200 物理像素宽，
/// 等于把预览放大两倍多来看，怎么看都是糊的。"放大 100%" 那一档是清楚的，
/// 反而衬得适应视图更糊。
struct SharpImageView: View {
    let previewPath: String
    let decodePath: String
    /// 带着 key 存：检视器翻页时这个 view 结构位置不变，@State 会原地保留 ——
    /// 不带 key 的话按 → 之后画面还是上一张，新照片的头信息配着旧画面，
    /// 数字键判的是新 id、看的是旧图。和 toggleZoom 里 requestedID 那道守卫同一类。
    @State private var loaded: (key: NSString, image: NSImage)?
    /// 图实际显示出来的尺寸（点），量出来才知道要渲染多少设备像素。
    @State private var displayed: CGSize = .zero
    /// 上一次换上成品的是哪张照片、多大长边：同一张换了长边才是在拖窗口（要等一拍），换照片不等。
    @State private var lastRender: (photo: String, edge: Int)?

    /// 中间那张解码的上限（6K 显示器上也够用）。实际解多大看原图和取景区，见 FitCache.decodeSize：
    /// 24–40 MP 的 JPEG 解原图的一半（DCT 缩放，不整张解）；RAW 反正要完整 demosaic 再缩，还是 4096。
    static let fitMaxPixel = 4096

    private var longEdge: Int { Self.edge(of: displayed) }

    /// 取景区（点）要多少设备像素长边，按 256 分档。
    @MainActor static func edge(of size: CGSize) -> Int {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        return SharpRenderer.bucket(max(size.width, size.height) * scale)
    }

    /// 定解码尺寸用的长边：还没量到尺寸时用预取用的那个（最近量到的，或者主屏幕整屏），好命中预取解好的那张，
    /// 量到以后也多半还是同一个尺寸（见 decodeSize：够用就一律要一半），同一张不解两遍。
    private var decodeEdge: Int { displayed == .zero ? FitCache.expectedEdge : longEdge }

    var body: some View {
        // 文件头还没读过（第一次见这张）就还没有解码的键，任务里在后台读完再说。
        let decodedKey = FitCache.cachedHeader(path: decodePath).map {
            ThumbCache.key(decodePath, FitCache.decodeSize(header: $0, display: decodeEdge))
        }
        // 成品按 (文件, 目标长边) 缓存，和解码缓存住同一个 NSCache（相邻预取也按这个键先渲好）。
        let renderedKey = FitCache.renderedKey(path: decodePath, edge: longEdge)
        let mine = loaded?.key == renderedKey || (decodedKey != nil && loaded?.key == decodedKey) ? loaded?.image : nil
        let shown = mine
            ?? FitCache.cache.object(forKey: renderedKey)
            ?? decodedKey.flatMap { FitCache.cache.object(forKey: $0) }
            ?? ThumbCache.cached(previewPath, 1024)
        return Group {
            if let shown {
                Image(nsImage: shown).interpolation(.high).resizable().aspectRatio(contentMode: .fit)
            } else {
                Rectangle().fill(.gray.opacity(0.2))
            }
        }
        .background(GeometryReader { geo in
            Color.clear.onChange(of: geo.size, initial: true) {
                displayed = geo.size
                if geo.size.width > 0, geo.size.height > 0 {
                    FitCache.displayEdge = Self.edge(of: geo.size)
                    FitCache.displayAspect = geo.size.width / geo.size.height
                }
            }
        })
        .task(id: renderedKey) {
            if let done = FitCache.cache.object(forKey: renderedKey) {
                loaded = (renderedKey, done)
                if displayed != .zero { lastRender = (decodePath, longEdge) }
                return
            }
            let d = decodePath
            let wanted = decodeEdge
            let header: FitCache.Header?
            if let known = FitCache.cachedHeader(path: d) {
                header = known
            } else {
                header = await Task.detached(priority: .userInitiated) { FitCache.header(path: d) }.value
                guard !Task.isCancelled else { return }
            }
            let px = FitCache.decodeSize(header: header, display: wanted)
            let decodedKey = ThumbCache.key(d, px)
            // 1. 预览先上（多半已在缓存里，没有就解一张 1024 的，很快）。解码已经在缓存里（预取过、
            //    或者只是换了长边）就不用：以前 loaded 还是上一张的键，翻到预取好的照片也照样先解一张 1024。
            let warm = FitCache.cache.object(forKey: decodedKey)
            if warm == nil, loaded?.key != decodedKey, loaded?.key != renderedKey {
                let p = previewPath
                let quick = await Task.detached(priority: .userInitiated) { LiveBox(ThumbCache.load(path: p, maxPixel: 1024)) }
                    .value.value
                if let quick {
                    guard !Task.isCancelled else { return }
                    loaded = (decodedKey, quick)
                }
            }
            // 2. 解码（尺寸见 FitCache.decodeSize；预取在解的同一张就等它，不另解）。
            var decodedImage = warm
            if decodedImage == nil { decodedImage = await FitCache.load(path: d, maxPixel: px).value }
            guard let decoded = decodedImage, !Task.isCancelled else { return }
            loaded = (decodedKey, decoded)
            // 3. 还没量到尺寸就先停在这，量到后 renderedKey 变化会再进来。
            guard displayed != .zero else { return }
            // 量到的还是上一张的形状（翻到横竖不同的一张，这张一换上马上会重量一次）：等一拍。长边档位变了，这个任务
            // 会被取消、按新尺寸重进，不按上一张的长边白渲一张；档位碰巧没变就照样按它渲（成品只看档位）。
            let measuredAspect = displayed.width / max(1, displayed.height)
            let imageAspect = decoded.size.width / max(1, decoded.size.height)
            if abs(imageAspect - measuredAspect) > measuredAspect * 0.02 {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }
            }
            let edge = longEdge
            // 窗口拖动时每个 256 档只渲染一次，中间的档位让它取消掉。只有同一张照片换了长边才是在拖窗口；
            // 换照片（翻页）、第一次量到尺寸不等 —— 以前每翻一页都白等 80 ms 才换上清晰版。
            if let last = lastRender, last.photo == d, last.edge != edge {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }
            }
            let source = LiveBox(decoded)
            let rendered = await Task.detached(priority: .userInitiated) {
                LiveBox(FitCache.sharpened(source.value, path: d, edge: edge))
            }.value.value
            guard !Task.isCancelled, let rendered else { return }
            loaded = (renderedKey, rendered)
            lastRender = (d, edge)
        }
    }
}

// MARK: - Full-res decode cache (inspector zoom)

/// TRUE full-resolution decodes for the inspector's zoom mode. The grid previews
/// are only 1024px and a capped decode hides exactly the eyelash-level focus
/// detail a photographer zooms in to check — so no size cap here (a 40MP frame
/// is ~160MB decoded; the cache keeps only a couple).
enum FullResCache {
    static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 2
        // two ~40MP frames on a 16GB machine; a 61MP pair evicts down to one
        c.totalCostLimit = ThumbCache.budget(fraction: 0.04, cap: 600_000_000)
        return c
    }()

    static func load(path: String) -> NSImage? {
        if let hit = cache.object(forKey: path as NSString) { return hit }
        // 20000 = 不设上限。竖拍走 UprightDecode 的 vImage 转正（和 ImageIO 带变换逐字节一样，4000 万像素少 ~0.15 s CPU）。
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = UprightDecode.thumbnail(source, url: url, maxPixel: 20000) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(image, forKey: path as NSString, cost: cg.width * cg.height * 4)
        return image
    }

    /// 在解的原图（同一张只解一份）：放大时预解下一张（ViewerZoom），预解还没完就翻到了，等那一份 —— 不然同一个文件
    /// 两份整幅解码一起跑，40 MP 一份 160 MB。和 FitCache.Book 同一个写法。
    private final class InFlight: @unchecked Sendable {
        private let lock = NSLock()
        private var tasks: [String: Task<LiveBox<NSImage?>, Never>] = [:]

        /// 这张已经有人在解就交出那一份，没有才 `start` 一个（在锁里登记，任务要等锁放了才能 finish）。
        func task(for path: String, start: () -> Task<LiveBox<NSImage?>, Never>) -> Task<LiveBox<NSImage?>, Never> {
            lock.lock(); defer { lock.unlock() }
            if let running = tasks[path] { return running }
            let made = start()
            tasks[path] = made
            return made
        }

        func finish(_ path: String) {
            lock.lock(); defer { lock.unlock() }
            tasks[path] = nil
        }
    }
    private static let inFlight = InFlight()

    /// 后台解原图（进缓存）。同一张已经在解（预解的）就等那一份，不另起。
    static func image(path: String, priority: TaskPriority = .userInitiated) async -> LiveBox<NSImage?> {
        if let hit = cache.object(forKey: path as NSString) { return LiveBox(hit) }
        let task = inFlight.task(for: path) {
            Task.detached(priority: priority) { () -> LiveBox<NSImage?> in
                let image = load(path: path)
                inFlight.finish(path)
                return LiveBox(image)
            }
        }
        return await task.value
    }
}

// MARK: - 对焦高亮 (focus peaking)

/// 100% 视图上叠一层红色：Laplacian（二阶导）在本图 97 分位以上的像素。看合焦落在
/// 眼睛还是耳朵，C1 / Narrative 都有，Aftershoot 反而没有。
/// - 用二阶导不用梯度：第一版用梯度幅值，把糊掉但反差大的整个背景全标红了。
/// - 在 ≤4096 长边上算，不是 2048：缩到 2048 会把"稍软"和"锐利"都压成一像素过渡，
///   区分度就没了。不从 1024 预览算。
/// - 阈值用分位数不用绝对值：绝对值换一张曝光就失效。
/// - 按 decodePath 缓存；调用方也要按 key 存，翻页后上一张的遮罩盖在这一张上
///   比没有遮罩更糟。
enum FocusMask {
    static let cache: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.countLimit = 2  // 4096 长边的 RGBA 遮罩 ~45MB 一张
        return c
    }()
    static let maxEdge = 4096
    static let percentile = 0.97

    static func compute(from image: NSImage, key: String) -> CGImage? {
        if let hit = cache.object(forKey: key as NSString) { return hit }
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale = min(1, CGFloat(maxEdge) / CGFloat(max(cg.width, cg.height)))
        let w = max(3, Int(CGFloat(cg.width) * scale)), h = max(3, Int(CGFloat(cg.height) * scale))
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = rgba.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        let gray = Metrics.grayscale(rgba: rgba, width: w, height: h)
        let grad = Metrics.laplacianMagnitude(gray: gray, width: w, height: h)
        // 每 8 个像素采一个算分位数，够准且快。
        var sample: [Float] = []
        sample.reserveCapacity(w * h / 8 + 1)
        var i = 0
        while i < grad.count { sample.append(grad[i]); i += 8 }
        sample.sort()
        guard !sample.isEmpty else { return nil }
        let threshold = max(1, sample[min(sample.count - 1, Int(Double(sample.count) * percentile))])
        var mask = [UInt8](repeating: 0, count: w * h * 4)
        for p in 0..<(w * h) where grad[p] > threshold {
            // premultipliedLast：红 × alpha(0.8)
            mask[p * 4] = 204; mask[p * 4 + 3] = 204
        }
        let data = Data(mask)
        guard let provider = CGDataProvider(data: data as CFData),
              let out = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        cache.setObject(out, forKey: key as NSString)
        return out
    }
}

// MARK: - Native zoom pane (NSScrollView magnification)

/// AppKit-native 1:1 viewer. NSScrollView's own magnification handles the
/// trackpad pinch — smooth, continuous, anchored at the pointer, exactly the
/// 预览.app feel. Double-click toggles fit ↔ 100%. SwiftUI's ScrollView can't
/// do this: it exposes no content-offset control, so pinch zoom can't anchor.
struct ZoomPane: NSViewRepresentable {
    enum Entry {
        /// Open at fit × factor — pinch-to-enter carries its own gesture factor
        /// so the transition continues the motion instead of teleporting.
        case fit(factor: CGFloat)
        /// Open at 100% (one image pixel per physical pixel).
        case hundred
    }

    let image: NSImage
    let entry: Entry
    /// Primary-face box (normalized top-left) drawn as a layer on the image.
    let faceBbox: [Double]?
    let boxColor: NSColor
    /// 对焦高亮遮罩（和 image 同一张的，见 FocusMask），nil = 关。
    var focusMask: CGImage? = nil
    /// 进入时让这个点（归一化、左上原点）落在视图正中，而不是图片中心 —— 连拍挑选
    /// 每格按各自的人脸居中。
    var anchor: CGPoint? = nil
    /// 连拍挑选几格联动（拖动/捏合/双击跟着走），nil = 独立。
    var link: ZoomLink? = nil
    /// 单击回调（连拍挑选用来选这一格）：SwiftUI 的点击手势落不到 NSScrollView 上。
    var onClick: (() -> Void)? = nil
    /// 双击回调（在它自己切完 适应 ↔ 100% 之后调）：连拍挑选拿它撤回第一下单击改掉的草稿。
    var onDoubleClick: (() -> Void)? = nil

    final class Coordinator: NSObject, NSGestureRecognizerDelegate {
        weak var scroll: NSScrollView?
        var overlayLayer: CALayer?
        var maskLayer: CALayer?
        var boundsObserver: NSObjectProtocol?
        weak var link: ZoomLink?
        var onClick: (() -> Void)?
        var onDoubleClick: (() -> Void)?

        @MainActor @objc func clicked(_ gesture: NSClickGestureRecognizer) {
            // 双击的第二下也会再来一次单击：只认真正的单击。
            guard !ClickGuard.isRepeatClick else { return }
            onClick?()
        }

        /// 单击和双击都要：单击切当前格，双击照旧在适应/100% 之间切。
        func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool {
            true
        }

        @objc func doubleClicked(_ gesture: NSClickGestureRecognizer) {
            guard let scroll, let doc = scroll.documentView else { return }
            let backing = scroll.window?.backingScaleFactor ?? 2
            let hundred = 1.0 / backing
            let fit = ZoomPane.fitMagnification(scroll)
            // At (or near) 100% → back to fit; anywhere else → 100% at the
            // clicked point, so the detail you aimed at stays under the cursor.
            let target = abs(scroll.magnification - hundred) < 0.01 ? fit : hundred
            let point = gesture.location(in: doc)
            if MainActor.assumeIsolated({ AppMotion.reduce }) {
                scroll.setMagnification(target, centeredAt: point)  // 减少动态效果：直接到位（UX-12）
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.25
                    scroll.animator().setMagnification(target, centeredAt: point)
                }
            }
            onDoubleClick?()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func fitMagnification(_ scroll: NSScrollView) -> CGFloat {
        guard let doc = scroll.documentView,
              doc.frame.width > 0, doc.frame.height > 0,
              scroll.bounds.width > 0, scroll.bounds.height > 0 else { return 1 }
        return min(scroll.bounds.width / doc.frame.width,
                   scroll.bounds.height / doc.frame.height)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.contentView = CenteringClipView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.allowsMagnification = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .black

        let imageView = NSImageView()
        imageView.image = image
        imageView.imageScaling = .scaleAxesIndependently
        imageView.frame = NSRect(origin: .zero, size: image.size)
        imageView.wantsLayer = true
        // 适应 ↔ 100% 之间的每一档都是在缩小一张几千万像素的图层。默认的线性
        // 缩小滤波只采样相邻 4 个像素，高频细节（发丝、睫毛、织物）会闪烁/锯齿，
        // 看着就是"不清晰"。三线性 = mipmap，每一档都是正经重采样过的 ——
        // Capture One 那种任何倍率下都干净的手感就是这个。
        imageView.layer?.minificationFilter = .trilinear
        imageView.layer?.magnificationFilter = .linear
        scroll.documentView = imageView

        let doubleClick = NSClickGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.doubleClicked(_:)))
        doubleClick.numberOfClicksRequired = 2
        imageView.addGestureRecognizer(doubleClick)
        if onClick != nil {
            let click = NSClickGestureRecognizer(
                target: context.coordinator, action: #selector(Coordinator.clicked(_:)))
            click.numberOfClicksRequired = 1
            click.delegate = context.coordinator
            doubleClick.delegate = context.coordinator
            imageView.addGestureRecognizer(click)
        }

        context.coordinator.scroll = scroll
        context.coordinator.onClick = onClick
        context.coordinator.onDoubleClick = onDoubleClick
        context.coordinator.link = link
        if link != nil {
            scroll.contentView.postsBoundsChangedNotifications = true
            // queue: nil = 在发通知的线程上同步回调。给 .main 会被排成异步，联动时的重入
            // 保护就拦不住 A 带 B、B 又带回 A 的来回弹。
            context.coordinator.boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: nil
            ) { [weak coordinator = context.coordinator] _ in
                guard let coordinator, let scroll = coordinator.scroll else { return }
                coordinator.link?.changed(scroll)
            }
        }
        // Bounds are zero until layout — apply the entry magnification after
        // the first pass.
        DispatchQueue.main.async { self.applyEntry(scroll) }
        syncOverlay(context.coordinator)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.onClick = onClick
        context.coordinator.onDoubleClick = onDoubleClick
        if let imageView = scroll.documentView as? NSImageView, imageView.image !== image {
            imageView.image = image
            imageView.frame = NSRect(origin: .zero, size: image.size)
            DispatchQueue.main.async { self.applyEntry(scroll) }
        }
        syncOverlay(context.coordinator)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        if let observer = coordinator.boundsObserver {
            NotificationCenter.default.removeObserver(observer)
            coordinator.boundsObserver = nil
        }
        coordinator.link?.unregister(scroll)
    }

    private func applyEntry(_ scroll: NSScrollView) {
        guard scroll.bounds.width > 0 else { return }
        let backing = scroll.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2
        let fit = Self.fitMagnification(scroll)
        scroll.minMagnification = min(fit, 1 / backing) * 0.5
        scroll.maxMagnification = 3.0 / backing  // 300% actual pixels
        let target: CGFloat
        switch entry {
        case .fit(let factor):
            target = min(scroll.maxMagnification, fit * max(1, factor))
        case .hundred:
            target = 1.0 / backing
        }
        guard let doc = scroll.documentView else {
            scroll.magnification = target
            return
        }
        if let anchor {
            // setMagnification(_:centeredAt:) 只是让那个点在屏幕上不动，并不居中 ——
            // 以前从图片中心进，恰好中心本来就在视图中间才看着像居中。指定点要自己滚过去。
            let point = Self.docPoint(anchor, in: doc)
            scroll.magnification = target
            Self.center(scroll, on: point)
            // 先按自己的人脸摆好再入伙：入伙时联动会把大家当前的倍率/偏移套过来。
            link?.register(scroll, anchor: point)
        } else {
            // Centered on the image middle; the user pans/zooms from there.
            scroll.setMagnification(
                target,
                centeredAt: NSPoint(x: doc.frame.midX, y: doc.frame.midY))
            link?.register(scroll, anchor: NSPoint(x: doc.frame.midX, y: doc.frame.midY))
        }
    }

    /// 归一化、左上原点 → 文档坐标（AppKit 左下原点，单位 = 图像像素）。
    static func docPoint(_ point: CGPoint, in doc: NSView) -> NSPoint {
        NSPoint(x: point.x * doc.frame.width, y: (1 - point.y) * doc.frame.height)
    }

    /// 把文档里的某一点滚到可视区正中（贴边时由 CenteringClipView 兜住）。
    static func center(_ scroll: NSScrollView, on point: NSPoint) {
        let clip = scroll.contentView
        let size = clip.bounds.size
        clip.scroll(to: NSPoint(x: point.x - size.width / 2, y: point.y - size.height / 2))
        scroll.reflectScrolledClipView(clip)
    }

    private func syncOverlay(_ coordinator: Coordinator) {
        coordinator.overlayLayer?.removeFromSuperlayer()
        coordinator.overlayLayer = nil
        // 遮罩铺满整个图层，跟着 magnification 一起缩放。
        coordinator.maskLayer?.removeFromSuperlayer()
        coordinator.maskLayer = nil
        if let mask = focusMask, let imageView = coordinator.scroll?.documentView {
            let layer = CALayer()
            layer.frame = CGRect(origin: .zero, size: image.size)
            layer.contents = mask
            layer.contentsGravity = .resize
            layer.minificationFilter = .trilinear
            layer.isGeometryFlipped = false
            imageView.layer?.addSublayer(layer)
            coordinator.maskLayer = layer
        }
        guard let bbox = faceBbox, bbox.count == 4,
              let imageView = coordinator.scroll?.documentView else { return }
        let w = image.size.width, h = image.size.height
        let layer = CALayer()
        // Normalized top-left bbox → AppKit's bottom-left origin.
        layer.frame = CGRect(x: bbox[0] * w, y: h - bbox[3] * h,
                             width: (bbox[2] - bbox[0]) * w,
                             height: (bbox[3] - bbox[1]) * h)
        layer.borderColor = boxColor.cgColor
        layer.borderWidth = 2
        imageView.layer?.addSublayer(layer)
        coordinator.overlayLayer = layer
    }
}

/// Keeps an undersized document centered in the scroll view (fit mode / small
/// images) instead of pinned to the bottom-left corner.
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let doc = documentView else { return rect }
        if doc.frame.width < rect.width {
            rect.origin.x = doc.frame.minX - (rect.width - doc.frame.width) / 2
        }
        if doc.frame.height < rect.height {
            rect.origin.y = doc.frame.minY - (rect.height - doc.frame.height) / 2
        }
        return rect
    }
}

// MARK: - Face crop strip

/// Mid-size decodes for face crops when the 1024px preview is too small for
/// the face: 2048px from the original, cached. Kept small — a 10-frame RAW
/// burst used to trigger 10 concurrent 2560px RAW decodes on inspector open.
enum FaceStripCache {
    static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 8
        c.totalCostLimit = ThumbCache.budget(fraction: 0.015, cap: 150_000_000)
        return c
    }()

    /// Serialises original-file decodes: they are the expensive path (a RAW
    /// demosaic each), and the strip asks for up to ten at once. Async so the
    /// waiting happens on this queue, not on parked cooperative-pool threads.
    static let decodeQueue = DispatchQueue(label: "facestrip.decode", qos: .userInitiated)

    /// RAW 内嵌的 JPEG 至少要这么大才拿来裁脸（长边）：走到原图解码就是脸在 1024 的分析预览上太小，内嵌的也只有 1024
    /// 左右（不少机身只嵌一张小的）就白取了，照旧整幅解。1.5 倍预览：索尼 1616、富士 1920、佳能 / 尼康整幅的都够。
    static let embeddedMinEdge = ImageLoader.previewMaxPixel * 3 / 2

    /// 一次原图解码请求的取消旗（优化分析 NP5）：串行队列取消不了，以前翻得快、连拍挑选换组时排着的整幅 RAW 解码一个不少地
    /// 跑完。现在格子不在了（FaceCropView 的任务取消）就立起来，排到它时直接跳过。
    private final class Request: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
        }

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
    }

    /// 原图解码（2048，进缓存）。纯 RAW 场次先取相机内嵌的 JPEG（和网格、大图同一条路：ThumbCache.decode），够大才用；
    /// 不够大、或者不是 RAW 的照旧整幅解（参数和以前一样）。调用的任务取消了、排到时还没开始解的就不解，返回 nil。
    static func decode(path: String, aspect: CGFloat? = nil) async -> NSImage? {
        if let hit = cache.object(forKey: path as NSString) { return hit }
        let request = Request()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                decodeQueue.async {
                    if let hit = cache.object(forKey: path as NSString) {
                        continuation.resume(returning: hit)
                        return
                    }
                    guard !request.isCancelled,
                          let image = ThumbCache.decode(path: path, maxPixel: 2048, embeddedMinEdge: embeddedMinEdge,
                                                        embeddedAspect: aspect)
                    else {
                        continuation.resume(returning: nil)
                        return
                    }
                    cache.setObject(image, forKey: path as NSString, cost: Int(image.size.width * image.size.height * 4))
                    continuation.resume(returning: image)
                }
            }
        } onCancel: {
            request.cancel()
        }
    }

    /// Face wide enough on the 1024px preview to read eyes from it — then the
    /// preview (already cached for the grid) is the source, no original decode.
    static let previewFaceMinWidth = 110.0

    /// 特写边长（设备像素）到这么大就算「大特写」（审片黑边里、看单张右栏一张脸占满栏宽，GP-02）：脸要从大图里裁。
    static let largeCropPixels = 300.0

    /// `pixels` = 特写要显示的设备像素边长；`display` = 大图的长边档位（FitCache.expectedEdge，主线程上取好传进来）。
    static func source(previewPath: String, decodePath: String, bbox: [Double],
                       pixels: Double = 0, display: Int = 0) async -> NSImage? {
        guard bbox.count == 4 else { return nil }
        let widthOnPreview = (bbox[2] - bbox[0]) * Double(ImageLoader.previewMaxPixel)
        // 预览上的脸够宽才用预览。大特写另按要显示的像素算（放大超过 1.25 倍就糊了）；小的（连拍挑选每格、场内表情、
        // 审片角上 76pt）照旧只看 110：不然预览上 110–150 像素宽的脸改去排 2048 的原图解码，一组十张 RAW 就是十次整幅解（NP5）。
        let need: Double = pixels >= largeCropPixels ? pixels * 0.8 : 0
        if widthOnPreview >= max(previewFaceMinWidth, need),
           let preview = ThumbCache.load(path: previewPath, maxPixel: ImageLoader.previewMaxPixel) {
            return preview
        }
        // 大图那边已经解过的（审片 / 挑选 / 检视器的大图、相邻预取都会解，JPEG 多半是原图的一半）：直接拿来裁，
        // 不再为一张脸单独排一张 2048 的原图解码 —— 那个队列是串行的、取消不了，翻得快会越排越长。
        // 人脸框是按分析预览（整幅解码、转正）的画面归一化的，拿来裁的图画幅要和它一样：RAW 内嵌的 JPEG 在机内设了 16:9 / 1:1
        // 画幅、做了畸变校正时取景和整幅解码不一样，按框裁出来的脸会偏（小脸偏几个百分点就把眼睛裁掉）—— 对不上就不用它。
        let aspect = previewAspect(previewPath)
        if let fit = FitCache.cachedDecode(path: decodePath), sameAspect(fit.size, aspect) {
            return fit
        }
        // 大特写：等大图那一张（和 SharpImageView 同一个尺寸、同一个键，正在解就等那一份，不另解）。2048 的那张里 40 MP 竖片
        // 的脸只有约 180 像素，放到 260pt（520 像素）是糊的；大图（一半 = 3864）里约 350 像素（优化分析 GP-02 复核）。
        // 只给大特写：连拍挑选每格底下那排 60–96pt 的小脸照旧走 2048，不然一组十张一出来就排十张大图解码（NP5）。
        if pixels >= largeCropPixels {
            let size = FitCache.decodeSize(header: FitCache.header(path: decodePath), display: display)
            if let fit = await FitCache.load(path: decodePath, maxPixel: size).value, sameAspect(fit.size, aspect) {
                return fit
            }
        }
        return await decode(path: decodePath, aspect: aspect)
    }

    /// 分析预览转正后的宽高比（只读文件头）；读不到 = nil（不比）。
    private static func previewAspect(_ path: String) -> CGFloat? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let size = WatermarkEngine.uprightSize(of: source), size.width > 0, size.height > 0 else { return nil }
        return CGFloat(size.width) / CGFloat(size.height)
    }

    /// 宽高比差 2% 以内（aspect 是 nil = 不比，算对得上）。
    static func sameAspect(_ size: CGSize, _ aspect: CGFloat?) -> Bool {
        guard let aspect, size.width > 0, size.height > 0 else { return true }
        return abs(size.width / size.height - aspect) <= aspect * 0.02
    }
}

/// One face close-up with an eye-state ring: green = eyes open, red = closed,
/// gray = undeterminable. The whole point is that the photographer never has to
/// zoom manually just to check eyes.
struct FaceCropView: View {
    /// cropping(to:) 和整幅解码共用同一块像素 —— 不另画一份，一张 76pt 的小脸会把整张 2048/4096 的
    /// 解码一直留在内存里（缓存早就放掉了它也放不掉）。
    nonisolated static func ownPixels(_ image: CGImage) -> CGImage? {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? srgb
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    let previewPath: String
    let decodePath: String
    let face: FaceInfo
    /// 边长（点）。检视器 84（一张脸时占满右栏），审片 76（竖片放进黑边时 220–260，GP-02），连拍挑选每格底下 60–96（按格子大小）。
    var size: CGFloat = 84
    /// 到这么大（点）算大特写：从大图里裁（FaceStripCache.largeCropPixels 按 2 倍屏算的那一档），换档要重裁。
    static let largeSize: CGFloat = 150
    /// 连拍挑选按人对齐后的睁眼档（多了黄色「眯眼」）；nil = 只看这张脸自己的睁闭眼。
    var eye: FaceAlignment.Eye? = nil
    /// 这个人在本组里眼睛最好的那张：右上角一颗绿星。
    var bestEyes = false

    @State private var crop: NSImage?

    /// 睁 / 眯 / 闭 / 看不出。
    private enum EyeLook { case open, squint, closed, unknown }

    private var eyeLook: EyeLook {
        if let eye {
            switch eye {
            case .open: return .open
            case .squint: return .squint
            case .closed: return .closed
            case .unknown: return .unknown
            }
        }
        switch face.eyeClosed {
        case .some(true): return .closed
        case .some(false): return .open
        case .none: return .unknown
        }
    }

    /// 圈：一半压在界面底色上（检视器、连拍挑选的栏），用主题的判决色 / 提醒黄（相纸压深过）。
    private var ringColor: Color {
        switch eyeLook {
        case .open: return AppPalette.pick
        case .squint: return AppPalette.caution
        case .closed: return AppPalette.reject
        case .unknown: return .gray
        }
    }

    /// 右下角的眼睛记号画在黑圆上（压在照片上）：一律系统亮色。以前跟圈同色，相纸压深过的绿在黑圆上只有 1.5:1（优化分析
    /// 2026-11-18 复核补充 1）。
    private var badgeColor: Color {
        switch eyeLook {
        case .open: return OnPhotoPalette.pick
        case .squint: return OnPhotoPalette.caution
        case .closed: return OnPhotoPalette.reject
        case .unknown: return .gray
        }
    }

    private var eyeSymbol: String {
        if eye == .closed || (eye == nil && face.eyeClosed == true) { return "eye.slash.fill" }
        return "eye.fill"
    }

    var body: some View {
        Group {
            if let crop {
                Image(nsImage: crop).resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.gray.opacity(0.2))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ringColor, lineWidth: 3))
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: eyeSymbol)
                .font(.caption2)
                .padding(2)
                .background(.black.opacity(0.6), in: Circle())
                .foregroundStyle(badgeColor)
                .padding(2)
        }
        .overlay(alignment: .topTrailing) {
            if bestEyes {
                Image(systemName: "star.fill")
                    .font(.system(size: 9, weight: .bold))
                    .padding(3)
                    .background(.black.opacity(0.6), in: Circle())
                    .foregroundStyle(Verdict.pick.onPhotoColor)
                    .padding(2)
                    .help("这个人在本组里眼睛睁得最好的一张")
            }
        }
        .task(id: decodePath + face.bbox.description + (size >= Self.largeSize ? "#L" : "")) {
            // 换了照片 / 换了脸：先清掉，别让上一张的脸挂在新照片的睁闭眼圈底下。
            crop = nil
            // 翻得快时先等一拍：被翻过去的格子在这里就取消了，不会去排原图解码。
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            let path = decodePath
            let preview = previewPath
            let bbox = face.bbox
            // 要显示多少设备像素：大特写（GP-02）从大图里裁，见 FaceStripCache.source。
            let pixels = Double(size * (NSScreen.main?.backingScaleFactor ?? 2))
            let display = FitCache.expectedEdge
            let work = Task.detached(priority: .userInitiated) { () -> LiveBox<NSImage?> in
                guard bbox.count == 4,
                      let decoded = await FaceStripCache.source(previewPath: preview, decodePath: path, bbox: bbox,
                                                                pixels: pixels, display: display),
                      let cg = decoded.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return LiveBox(nil) }
                let w = CGFloat(cg.width), h = CGFloat(cg.height)
                let rect = CGRect(x: bbox[0] * w, y: bbox[1] * h,
                                  width: (bbox[2] - bbox[0]) * w, height: (bbox[3] - bbox[1]) * h)
                guard let cropped = cg.cropping(to: rect), let owned = Self.ownPixels(cropped) else { return LiveBox(nil) }
                return LiveBox(NSImage(cgImage: owned, size: NSSize(width: owned.width, height: owned.height)))
            }
            // detached 的任务不跟着这个 .task 取消：格子不在了要转告它，FaceStripCache 排着队的原图解码才跳得过去（NP5）。
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            crop = result.value
        }
    }
}

// MARK: - Photo inspector (zoom + manual override + group compare)

struct PhotoInspector: View {
    @ObservedObject var store: BatchStore
    @Binding var inspectedID: String?
    /// The grid's current visible order — paging must match what's on screen.
    let gridOrder: [String]
    @State var currentID: String
    /// 放大（Z / 双击 / 捏合）：翻页不退出，原图按同一个倍数落在主脸上，开着时预解下一张（ViewerZoom，和审片共用）。
    /// 怎么进的放大（捏合 = 适应 × 捏合倍数，和手势接得上；双击 / 按钮 = 100%）也记在它里面。
    @StateObject private var zoom = ViewerZoom()
    /// 上一次往哪边翻（→ = 1）：放大时预解的是这个方向的下一张。
    @State private var direction = 1
    /// Live scale of the fit view while an entry pinch is in progress — visual
    /// feedback so the gesture never feels dead before zoom mode takes over.
    @State private var fitPinch: CGFloat = 1.0
    @State private var showOverlay = true
    /// 对焦高亮开关 + 当前这张的遮罩（带 key，翻页不串图）。
    @State private var focusPeak = false
    @State private var focusMask: (key: String, image: CGImage)?
    @State private var showShortcuts = false
    /// 「挑选本场」：关掉检视器，进全窗口的连拍挑选（参数是当前这张的 id，高亮先落在它上面）。
    /// 场内的取舍全在连拍挑选里做，检视器只看一张。
    let onPickTake: (String) -> Void

    init(store: BatchStore, inspectedID: Binding<String?>, gridOrder: [String], initialID: String,
         onPickTake: @escaping (String) -> Void) {
        self.store = store
        self._inspectedID = inspectedID
        self.gridOrder = gridOrder
        self._currentID = State(initialValue: initialID)
        self.onPickTake = onPickTake
    }

    private var item: BatchItem? {
        store.item(withID: currentID)
    }

    /// Navigation order = what the grid shows under the current filter.
    /// Exactly what the grid shows, handed down from BatchView. Recomputing it
    /// here from store.items only honoured verdictFilter, so ←/→ paged through
    /// photos the grid was hiding (reason chips, 只看临界, 按分组封面) and in a
    /// different order than the pick/usable/reject sections.
    private var visibleIDs: [String] { gridOrder }

    private func groupMembers(_ item: BatchItem) -> [BatchItem] {
        store.items.filter { $0.take == item.take }
    }

    var body: some View {
        // 左图右栏（优化分析 2026-11-10 U1）：以前一个 VStack 从上往下排 —— 照片、人脸、同场、场内表情、指标、EXIF、按钮，
        // 1440×900 里照片只占高度的 47%，下面三条每条右边空着八成宽度。现在照片占满左边全高，信息都进右边一栏（自己滚）。
        VStack(spacing: 0) {
            if let item {
                header(item)
                ThemedDivider()
                HStack(spacing: 0) {
                    imagePane(item)
                        .layoutPriority(1)
                    ThemedDivider(vertical: true)
                    sidebar(item)
                        .frame(width: Self.sidebarWidth)
                }
                ThemedDivider()
                bottomBar(item)
            } else {
                Text("照片不存在").padding()
            }
        }
        .frame(minWidth: 960, idealWidth: 1240, minHeight: 700, idealHeight: 880)
        .onChange(of: focusPeak) { refreshFocusMask() }
        .onChange(of: zoom.full?.path) { refreshFocusMask() }
        .onChange(of: currentID) { refreshFocusMask() }
        // ?：快捷键一览（看单张是 sheet，键盘落在它自己的窗口上，网格的 ? 接不到）。
        .shortcutsHotkey(isPresented: $showShortcuts)
        // 无头（--inspector-ui --press）：按键从这里进来，走和按钮、快捷键同一段代码。界面运行时从不发。
        .onReceive(BatchPerf.keys) { headlessKey($0) }
        .onAppear { if AppRuntime.headless { SnapshotPreview.viewer = { describe() } } }
    }

    /// 对焦高亮开关（按钮和 P 键）：没放大时打开 = 先放大再开（UX-06：以前按钮灰着、按 P 没反应，也不说为什么）。
    private func setFocusPeak(_ on: Bool) {
        if on, !zoom.on, let item { toggleZoom(item) }
        focusPeak = on
    }

    /// Esc：放大着先退出放大，再按才关闭（UX-06：以前放大着按 Esc 整个关掉回网格，审片里是退一层）。
    private func closeOrUnzoom() {
        if zoom.on { zoom.off() } else { inspectedID = nil }
    }

    /// 无头按键：和上面的按钮、快捷键调同一个函数（离屏窗口收不到键盘，见 BatchPerf.keys）。
    private func headlessKey(_ key: String) {
        guard let item else { return }
        switch key {
        case "→": step(1)
        case "←": step(-1)
        case "z": toggleZoom(item)
        case "p": setFocusPeak(!focusPeak)
        case "esc": closeOrUnzoom()
        case "1": store.setOverride(item.id, .pick)
        case "2": store.setOverride(item.id, .usable)
        case "3": store.setOverride(item.id, .reject)
        case "0": store.setOverride(item.id, nil)
        default: print("--press：看单张不认 \(key)")
        }
    }

    /// 无头打印：现在是哪张、放大开没开、原图是哪张的、对焦高亮。busy = 原图 / 遮罩还在算，等它。
    private func describe() -> (busy: Bool, text: String) {
        let path = item?.decodePath
        let mask = focusMask.map { URL(fileURLWithPath: $0.key).deletingPathExtension().lastPathComponent } ?? "无"
        // 拆开写（CI 的 Swift 6.1.2 类型检查碰到一长串 ?? / 三元 / + 会慢）。
        var hasFull = false
        if let path { hasFull = zoom.image(for: path) != nil }
        let maskPending: Bool = focusPeak && hasFull && focusMask?.key != path
        let verdict: String = item?.verdict.rawValue ?? "-"
        let peak: String = focusPeak ? "开" : "关"
        let text: String = "看单张 \(currentID) · 判决 \(verdict) · " + zoom.summary(for: path) + " · 对焦高亮 \(peak)（遮罩 \(mask)）"
        return (!zoom.settled || maskPending, text)
    }

    // MARK: header

    private func header(_ item: BatchItem) -> some View {
        HStack {
            Text(item.id).font(.headline)
            Text("场 \(item.take)").foregroundStyle(AppPalette.secondary)
            if (store.groupSizes[item.burstGroup] ?? 1) > 1 {
                Label("近似重复", systemImage: "square.stack.3d.down.right")
                    .font(.caption).foregroundStyle(AppPalette.warning)
                    .help("和同场的另一张几乎是同一张画面（2 秒内、画面几乎一模一样），" +
                          "自动「只留最佳」作用的就是这一层")
            }
            Label(item.verdict.rawValue, systemImage: item.verdict.symbol)
                .font(.caption).bold()
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(verdictColor(item.verdict).opacity(0.2), in: Capsule())
                .foregroundStyle(verdictColor(item.verdict))
            Spacer()
            if (store.takeSizes[item.take] ?? 1) > 1 {
                Button("挑选本场 (C)") { onPickTake(item.id) }
                    .keyboardShortcut("c", modifiers: [])
                    .help("进连拍挑选：本场照片并排上台，点一张 = 只留它，⏎ 确认并跳下一组，Z 一起放大到脸")
            }
            Toggle("分析框", isOn: $showOverlay).toggleStyle(.button)
            // 键位、按钮字和审片对齐（UX-06）：Z 放大、P 对焦高亮、Esc 先退出放大。对焦高亮不再灰着：没放大时按 = 先放大再开。
            Toggle("对焦高亮 (P)", isOn: Binding(get: { focusPeak }, set: { setFocusPeak($0) }))
                .toggleStyle(.button)
                .keyboardShortcut("p", modifiers: [])
                .help("100% 视图上红色标出合焦区域，看焦点落在眼睛还是耳朵 (P)；没放大时先放大")
            Button(zoom.on ? "适应窗口" : "放大 (Z)") {
                toggleZoom(item)
            }
            .keyboardShortcut("z", modifiers: [])
            .help("放大到 100%，落在主脸上（Z，双击照片也行）；放大着翻页保持放大。再按回到适应窗口")
            Button("在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.rawPath)])
            }
            Button("关闭") { closeOrUnzoom() }
                .keyboardShortcut(.escape, modifiers: [])
                .help("关闭 (Esc)。放大着时 Esc 先退出放大，再按才关闭（和审片一样）")
        }
        .padding(.horizontal).padding(.vertical, 10)
        .background(AppPalette.bar)
    }

    private func verdictColor(_ v: Verdict) -> Color { v.color }

    // MARK: image panes

    @ViewBuilder
    private func imagePane(_ item: BatchItem) -> some View {
        Group {
            if zoom.on, let full = zoom.image(for: item.decodePath) {
                // AppKit-native magnification: NSScrollView handles the pinch
                // itself — smooth, continuous, anchored at the pointer. The old
                // SwiftUI ScrollView + frame-resize approach re-laid the content
                // on every tick with no anchor control, which felt like the
                // zoom "jumping around".
                // 一张照片一个 ZoomPane（.id）：同一个滚动视图换图时，联动会按上一张的人脸算偏移（ViewerZoom）。
                ZoomPane(image: full,
                         entry: zoom.entry,
                         faceBbox: showOverlay ? item.faceBbox : nil,
                         boxColor: item.dynamicEyeClosed == true ? .systemRed : .systemYellow,
                         focusMask: focusPeak && focusMask?.key == item.decodePath ? focusMask?.image : nil,
                         anchor: ViewerZoom.faceAnchor(item.faceBbox),
                         link: zoom.link)
                    .id(item.decodePath)
            } else {
                // Async cached decode — a synchronous NSImage(contentsOfFile:)
                // here blocked the main thread on every open/photo switch.
                SharpImageView(previewPath: item.previewPath, decodePath: item.decodePath)
                    .overlay { analysisOverlay(item) }
                    .overlay(alignment: .bottomLeading) {
                        if zoom.loading(item.decodePath) { ViewerDecodingBadge() }
                    }
                    .scaleEffect(fitPinch)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                    .clipped()
                    .gesture(
                        // The pinch's own factor carries into zoom mode
                        // (fit × factor), so entry is continuous with the
                        // gesture instead of teleporting to 100%.
                        MagnifyGesture()
                            .onChanged { value in
                                fitPinch = max(1.0, value.magnification)
                            }
                            .onEnded { value in
                                let factor = value.magnification
                                fitPinch = 1.0
                                if factor > 1.1 {
                                    zoom.enter(path: item.decodePath, next: upcomingPath(), entry: .fit(factor: factor))
                                }
                            }
                    )
                    .onTapGesture(count: 2) { zoom.enter(path: item.decodePath, next: upcomingPath(), entry: .hundred) }
            }
        }
        .onAppear { prefetchNeighbors() }
        .onChange(of: currentID) {
            // 放大开着就保持（UX-01）：这张的原图解出来照同样的倍数落在主脸上，先显示适应窗口的图。
            fitPinch = 1.0
            zoom.show(self.item?.decodePath, next: upcomingPath())
            prefetchNeighbors()
        }
    }

    /// Warm the fit-view decode of the previous/next photo so ←/→ paging is
    /// instant instead of showing the gray placeholder.
    private func prefetchNeighbors() {
        let ids = visibleIDs
        guard let idx = ids.firstIndex(of: currentID) else { return }
        let display = FitCache.expectedEdge
        let sharp = FitCache.prefetchSharp
        for offset in [1, -1] {
            let n = idx + offset
            guard ids.indices.contains(n),
                  let neighbor = store.item(withID: ids[n]) else { continue }
            // 预取的是 SharpImageView 要换上去的那张清晰版（同一个解码尺寸，连锐化成品一起），翻到时直接命中缓存。
            let path = neighbor.decodePath
            Task.detached(priority: .utility) {
                await FitCache.prefetch(path: path, display: display, sharp: sharp)
            }
        }
    }

    /// Draws the primary-face box + its metrics directly on the photo, so 对焦
    /// judgement (which face was measured, how it scored, eye state) is visible
    /// in place instead of in a separate row.
    @ViewBuilder
    private func analysisOverlay(_ item: BatchItem) -> some View {
        if showOverlay, let b = item.faceBbox, b.count == 4 {
            GeometryReader { geo in
                let rect = CGRect(
                    x: b[0] * geo.size.width,
                    y: b[1] * geo.size.height,
                    width: (b[2] - b[0]) * geo.size.width,
                    height: (b[3] - b[1]) * geo.size.height
                )
                let eyeText = item.dynamicEyeClosed.map { $0 ? "闭眼!" : "睁眼" } ?? ""
                let qualityText = item.faceQuality.map { String(format: "质量 %.2f", $0) } ?? ""
                let info = ["对焦 \(BatchStore.focusText(item))", qualityText, eyeText]
                    .filter { !$0.isEmpty }.joined(separator: "  ")

                Rectangle()
                    .path(in: rect)
                    .stroke(item.dynamicEyeClosed == true ? OnPhotoPalette.reject : OnPhotoPalette.caution, lineWidth: 2)
                Text(info)
                    .font(.caption2.bold())
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(item.dynamicEyeClosed == true ? OnPhotoPalette.reject : OnPhotoPalette.caution)
                    .offset(x: rect.minX, y: max(2, rect.minY - 20))
            }
            .allowsHitTesting(false)
        }
    }

    // MARK: 右栏

    static let sidebarWidth: CGFloat = 320
    /// 右栏里小图一排排的列：场内表情 84（一排 3 张）、同场 68（一排 4 张），折行。「人脸」那一节按张数放大（faceTileSize）。
    private static let faceColumns = [GridItem(.adaptive(minimum: 84, maximum: 84), spacing: 8, alignment: .leading)]
    private static let memberColumns = [GridItem(.adaptive(minimum: 68, maximum: 68), spacing: 6, alignment: .top)]
    private static let signalColumns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .leading), count: 3)

    /// 右边那一栏：指标、拍摄参数、本地模型的话、人脸、同场、场内表情。自己滚；照片不跟着它挤。
    private func sidebar(_ item: BatchItem) -> some View {
        let members = groupMembers(item)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                signalsSection(item)
                if !item.faces.isEmpty { faceSection(item) }
                if members.count > 1 {
                    groupSection(item, members: members)
                    groupFaceCompareSection(item, members: members)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(AppPalette.panel)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(AppPalette.secondary)
    }

    /// Face close-ups with eye-state rings — scan this instead of zooming.
    /// 放大到栏宽（GP-02：以前固定 84pt、一排 3 张，一张脸时下面空着一大块，76–84pt 只看得出睁没睁眼）。
    private func faceSection(_ item: BatchItem) -> some View {
        let size = Self.faceTileSize(count: item.faces.count, width: Self.sidebarWidth - 28)
        return VStack(alignment: .leading, spacing: 6) {
            sectionTitle("人脸 \(item.faces.count)")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: size, maximum: size), spacing: 8, alignment: .leading)],
                      alignment: .leading, spacing: 8) {
                ForEach(Array(item.faces.enumerated()), id: \.offset) { _, face in
                    FaceCropView(previewPath: item.previewPath, decodePath: item.decodePath, face: face, size: size)
                }
            }
        }
    }

    /// 看单张右栏的人脸特写边长（纯函数，--viewer-zoom-selftest 测）：一张脸占满栏宽，2–4 张一排两张，再多一排三张。
    nonisolated static func faceTileSize(count: Int, width: CGFloat) -> CGFloat {
        let perRow: CGFloat = count <= 1 ? 1 : (count <= 4 ? 2 : 3)
        return ((width - (perRow - 1) * 8) / perRow).rounded(.down)
    }

    /// 同一场的全部照片；点击切换，当前那张高亮。场内取舍（留哪张、其余废片）在
    /// 连拍挑选里做 —— 这里以前也有一套勾选定案条，同一个动作两套手势。
    private func groupSection(_ item: BatchItem, members: [BatchItem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("同场 \(members.count) 张")
            LazyVGrid(columns: Self.memberColumns, alignment: .leading, spacing: 6) {
                ForEach(members) { member in
                    groupStripCell(member)
                }
            }
        }
    }

    /// 一张同场照片，点击切过去看。
    private func groupStripCell(_ member: BatchItem) -> some View {
        VStack(spacing: 1) {
            // 整图 fit：竖拍被裁掉一半就看不出是哪一张。
            ThumbnailView(path: member.previewPath, fit: true)
                .frame(width: 68, height: 68)
                .background(Color(white: 0.10))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(member.id == currentID ? AppPalette.accent : verdictColor(member.verdict),
                                lineWidth: member.id == currentID ? 3 : 1.5)
                )
            Text(member.verdict.rawValue).font(.caption2)
                .foregroundStyle(verdictColor(member.verdict))
        }
        .contentShape(Rectangle())
        .onTapGesture { currentID = member.id }
        .help("点击=看这张 · 场内取舍按 C 进连拍挑选")
    }

    // MARK: info rows

    /// 右栏第一段：淘汰理由、各项指标、直方图、拍摄参数、本地模型的话。
    private func signalsSection(_ item: BatchItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !item.rejectReasons.isEmpty {
                Text(item.rejectReasons.map(BatchStore.reasonLabel).joined(separator: "、"))
                    .font(.callout).foregroundStyle(AppPalette.reject)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LazyVGrid(columns: Self.signalColumns, alignment: .leading, spacing: 10) {
                signal("对焦", BatchStore.focusText(item))
                    .help("判虚焦看这个数（和右栏「对焦下限」同一把尺）。带 ≈ 的是老版本分析的，按锐度折算，重新分析后才准")
                signal("锐度", String(format: "%.0f", item.sharpness))
                    .help("细节多少：同一组连拍里比谁更清楚、排序用；跟明暗、景别走，不拿它判虚焦")
                signal("人脸质量", item.faceQuality.map { String(format: "%.2f", $0) } ?? "-")
                signal("曝光裁切", String(format: "%.1f%%", item.worstClipPct * 100))
                signal("闭眼", item.dynamicEyeClosed.map { $0 ? "是" : "否" } ?? "-")
                if let deg = item.horizonDeg, abs(deg) > 1 {
                    signal("水平", String(format: "%+.1f°", deg))
                }
                if item.faceCount > 1 { signal("主体人数", "\(item.faceCount)") }
                if let expr = item.expressionScore { signal("表情分", "\(expr)") }
            }
            if !item.vlmRescued.isEmpty {
                Label("平反：" + item.vlmRescued.joined(separator: "、"), systemImage: "checkmark.seal.fill")
                    .font(.caption).foregroundStyle(AppPalette.pick)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HistogramView(path: item.previewPath)
                .frame(maxWidth: .infinity).frame(height: 56)
            exifRow(item)
            vlmInfo(item)
        }
    }

    /// The photographer's own language: shooting parameters + slow-shutter flag.
    @ViewBuilder
    private func exifRow(_ item: BatchItem) -> some View {
        if let exif = item.exif {
            VStack(alignment: .leading, spacing: 3) {
                Text(exif.summary).font(.caption).monospacedDigit().foregroundStyle(AppPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let lens = exif.lens {
                    Text(lens).font(.caption).foregroundStyle(AppPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if exif.slowShutter {
                    Label("低于安全快门", systemImage: "tortoise.fill")
                        .font(.caption).foregroundStyle(AppPalette.caution)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Primary-face crop of EVERY group member side by side — expression picking
    /// without flipping back and forth. Click a face to jump to that shot.
    @ViewBuilder
    private func groupFaceCompareSection(_ item: BatchItem, members: [BatchItem]) -> some View {
        let withFaces = members.filter { !$0.faces.isEmpty }
        if withFaces.count > 1 {
            VStack(alignment: .leading, spacing: 6) {
                sectionTitle("场内表情")
                LazyVGrid(columns: Self.faceColumns, alignment: .leading, spacing: 8) {
                    ForEach(withFaces) { member in
                        VStack(spacing: 1) {
                            FaceCropView(previewPath: member.previewPath, decodePath: member.decodePath,
                                         face: member.faces[0])
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(member.id == currentID ? AppPalette.accent : .clear, lineWidth: 3)
                                )
                            Text(member.verdict.rawValue).font(.caption2)
                                .foregroundStyle(verdictColor(member.verdict))
                        }
                        .onTapGesture { currentID = member.id }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func vlmInfo(_ item: BatchItem) -> some View {
        if !item.vlmCompositionIssues.isEmpty || item.vlmReason != nil {
            VStack(alignment: .leading, spacing: 2) {
                if !item.vlmCompositionIssues.isEmpty {
                    Text("构图问题: \(item.vlmCompositionIssues.joined(separator: "、"))")
                        .font(.caption).foregroundStyle(AppPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let reason = item.vlmReason {
                    Text("本地模型：\(reason)").font(.caption).foregroundStyle(AppPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func bottomBar(_ item: BatchItem) -> some View {
        HStack {
            Button("◀ 上一张") { step(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
            Spacer()
            verdictButtons(item)
            Button { showShortcuts.toggle() } label: { Image(systemName: "keyboard") }
                .buttonStyle(.plain)
                .foregroundStyle(AppPalette.secondary)
                .help("快捷键一览 (?)")
                .popover(isPresented: $showShortcuts, arrowEdge: .top) { ShortcutsPanel() }
            Spacer()
            Button("下一张 ▶") { step(1) }.keyboardShortcut(.rightArrow, modifiers: [])
        }
        .padding(.horizontal).padding(.vertical, 10)
        .background(AppPalette.bar)
    }

    private func signal(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(AppPalette.secondary)
            Text(value).font(.callout).monospacedDigit()
        }
    }

    @ViewBuilder
    private func verdictButtons(_ item: BatchItem) -> some View {
        let override = store.overrides[item.id]
        // 按钮上写键（UX-06，和审片的判决条一样）。看单张里改判不自动下一张：这里是看一张，审片才是过一串。
        HStack(spacing: 8) {
            Text("改判:").foregroundStyle(AppPalette.secondary)
            Button("精选  1") { store.setOverride(item.id, .pick) }
                .buttonStyle(.bordered)
                .tint(override == .pick ? AppPalette.pick : nil)
                .keyboardShortcut("1", modifiers: [])
            Button("可用  2") { store.setOverride(item.id, .usable) }
                .buttonStyle(.bordered)
                .tint(override == .usable ? AppPalette.usable : nil)
                .keyboardShortcut("2", modifiers: [])
            Button("废片  3") { store.setOverride(item.id, .reject) }
                .buttonStyle(.bordered)
                .tint(override == .reject ? AppPalette.reject : nil)
                .keyboardShortcut("3", modifiers: [])
            Button("恢复自动  0") { store.setOverride(item.id, nil) }
                .buttonStyle(.bordered)
                .disabled(override == nil)
                .keyboardShortcut("0", modifiers: [])
            Button("撤销") { store.undoLastOverride() }
                .buttonStyle(.bordered)
                .disabled(!store.canUndoOverride)
                .keyboardShortcut("z", modifiers: .command)
                .help("撤销上一次改判 (⌘Z)")
        }
    }

    /// Z / 按钮：放大开 ↔ 关。一张 40MP 原图要解码约 1 秒，期间用户可能已经 ←/→ 翻走了：ViewerZoom 里解好的图带着路径，
    /// 只给那一张用 —— 不然放大窗里是上一张、而头部信息和判决键作用在这一张。
    private func toggleZoom(_ item: BatchItem) {
        zoom.toggle(path: item.decodePath, next: upcomingPath())
    }

    /// 接着可能翻到的那张（上一次翻的方向）：放大开着时预解它的原图。
    private func upcomingPath() -> String? {
        let ids = visibleIDs
        guard let idx = ids.firstIndex(of: currentID), ids.indices.contains(idx + direction) else { return nil }
        return store.item(withID: ids[idx + direction])?.decodePath
    }

    /// 放大 + 开关都亮着、这张原图解好了才算；算完核对 key，翻页了就丢掉。
    private func refreshFocusMask() {
        guard focusPeak, zoom.on, let item, let full = zoom.image(for: item.decodePath) else { return }
        let key = item.decodePath
        if focusMask?.key == key { return }
        Task.detached(priority: .userInitiated) {
            let mask = FocusMask.compute(from: full, key: key)
            await MainActor.run {
                guard let mask, currentID == item.id else { return }
                focusMask = (key, mask)
            }
        }
    }

    private func step(_ delta: Int) {
        let ids = visibleIDs
        guard let idx = ids.firstIndex(of: currentID) else { return }
        let next = idx + delta
        if ids.indices.contains(next) {
            direction = delta
            currentID = ids[next]
        }
    }
}

// MARK: - Threshold metric histogram

/// Distribution of one analysis metric across the current shoot, with the
/// threshold line drawn on top — the slider stops being a blind drag: red bars
/// are the photos this line kills, before you commit to it.
struct MetricHistogram: View {
    /// 预先分好的箱（BatchStore.histogramBins），不再每次重绘对 3000 个值分箱。
    let bins: [Int]
    let range: ClosedRange<Double>
    let threshold: Double
    /// true = values BELOW the threshold are rejected (sharpness/quality);
    /// false = values above (exposure clipping).
    let killBelow: Bool
    /// Square-root x-axis for metrics bunched near zero (exposure clip) —
    /// linear would pile everything into the first bar.
    var sqrtScale: Bool = false
    /// 被线选中那一侧的颜色。阈值滑杆是"会被淘汰"所以用红；「同一场最大间隔」
    /// 选中的是"会并进同一场"，不是淘汰，用绿色，别让人误以为要删照片。
    var markColor: Color = AppPalette.reject

    private func position(_ v: Double) -> Double {
        let span = range.upperBound - range.lowerBound
        let f = max(0, min(1, (v - range.lowerBound) / span))
        return sqrtScale ? f.squareRoot() : f
    }

    var body: some View {
        let _ = BatchPerf.body("直方图")
        Canvas { context, size in
            let binCount = bins.count
            guard let maxBin = bins.max(), maxBin > 0 else { return }
            let barW = size.width / CGFloat(binCount)
            let tx = CGFloat(position(threshold)) * size.width
            for (i, count) in bins.enumerated() where count > 0 {
                let h = max(2, CGFloat(count) / CGFloat(maxBin) * size.height)
                let x = CGFloat(i) * barW
                let killed = killBelow ? (x + barW / 2) < tx : (x + barW / 2) >= tx
                context.fill(
                    Path(CGRect(x: x, y: size.height - h, width: max(1, barW - 1), height: h)),
                    with: .color(killed ? markColor.opacity(0.8) : AppPalette.histogramBar)
                )
            }
            var line = Path()
            line.move(to: CGPoint(x: tx, y: 0))
            line.addLine(to: CGPoint(x: tx, y: size.height))
            context.stroke(line, with: .color(AppPalette.ink.opacity(0.9)), lineWidth: 1)
        }
        .frame(height: 26)
        // 槽、柱子、线跟主题的深浅走（深色主题照旧；相纸下以前柱子对槽 1.3:1、白线看不见，TA-09）。
        .background(AppPalette.histogramTrough, in: RoundedRectangle(cornerRadius: 3))
    }
}

// MARK: - Histogram

/// Luminance histogram (64 bins) from the preview — photographers trust this
/// over any single exposure number.
struct HistogramView: View {
    let path: String
    @State private var bins: [Float]?

    var body: some View {
        Canvas { context, size in
            guard let bins, let maxValue = bins.max(), maxValue > 0 else { return }
            let barWidth = size.width / CGFloat(bins.count)
            for (i, value) in bins.enumerated() {
                let h = CGFloat(value / maxValue) * size.height
                let rect = CGRect(x: CGFloat(i) * barWidth, y: size.height - h,
                                  width: barWidth, height: h)
                context.fill(Path(rect), with: .color(AppPalette.lumaBar))
            }
        }
        .background(AppPalette.lumaTrough, in: RoundedRectangle(cornerRadius: 4))
        .task(id: path) {
            let p = path
            let computed = await Task.detached(priority: .utility) { () -> [Float]? in
                guard let image = ThumbCache.load(path: p, maxPixel: 512),
                      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      let (rgba, w, h) = ImageLoader.rgbaBuffer(cg) else { return nil }
                var hist = [Float](repeating: 0, count: 64)
                let n = w * h
                rgba.withUnsafeBufferPointer { src in
                    for i in 0..<n {
                        let luma = (299 * Int(src[i * 4]) + 587 * Int(src[i * 4 + 1]) + 114 * Int(src[i * 4 + 2])) / 1000
                        hist[min(63, luma >> 2)] += 1
                    }
                }
                return hist
            }.value
            guard !Task.isCancelled else { return }
            bins = computed
        }
    }
}

// MARK: - Fullscreen review mode

/// Photo Mechanic-style pro flow: one big photo, filmstrip below, right hand on
/// arrows, left hand on digits — a digit verdict AUTO-ADVANCES to the next shot.
struct ReviewView: View {
    @ObservedObject var store: BatchStore
    /// Paging order frozen when review mode opened (see BatchView.pagingOrder);
    /// verdicts are read live from the store so the header/filmstrip update.
    let orderIDs: [String]
    /// 进来时定死的：这一轮有没有留下的照片（全是废片 = 本来就是在审废片，「跳过废片」不起作用）。
    let rejectsSkippable: Bool
    @Binding var focusedID: String?
    @Binding var reviewMode: Bool
    /// C / 「挑选这一场」：审到连拍时直接去挑这一场（参数是当前这张的 id）。
    var onPickTake: (String) -> Void = { _ in }
    @State private var showShortcuts = false
    /// In-flow focus check: Z / double-click / pinch opens the full-res ZoomPane
    /// right here — no detour through the inspector and back.
    /// 翻页保持放大、落在主脸上、预解下一张原图（ViewerZoom，和看单张共用；UX-01 / 11-04 F16）。
    @StateObject private var zoom = ViewerZoom()
    /// 上一次往哪边翻（→ / 判完自动下一张 = 1）：放大时预解的是这个方向的下一张。
    @State private var direction = 1
    @State private var focusPeak = false
    @State private var focusMask: (key: String, image: CGImage)?
    /// 最后一遍过「留下的」时不走进废片区（默认开）。本来就只看废片（筛选了废片再进来审）时不起作用。
    @AppStorage("review.skipRejects", store: AppRuntime.viewDefaults) private var skipRejects = true
    /// 按完 1/2/3/0 自动翻到下一张时，屏幕上方闪一下刚才那张判成了什么（Lightroom 的「已设为留用」那种）。
    @State private var toast: (text: String, symbol: String, color: Color, token: Int)?

    /// 实际翻的顺序：开着「跳过废片」就去掉废片 —— 但正在看的这张一定留着（刚按 0 恢复的废片不能
    /// 从脚底下消失），整组都是废片时不跳（不然一张都翻不了）。
    private var order: [String] {
        guard skipping else { return orderIDs }
        return orderIDs.filter { $0 == focusedID || store.item(withID: $0)?.verdict != .reject }
    }

    private var skipping: Bool { skipRejects && rejectsSkippable }

    /// 顺序里的位置。order 要扫一遍全部照片（一万张），一次刷新里算一次传进来，别每处各算一遍。
    private func index(in order: [String]) -> Int {
        guard let id = focusedID, let idx = order.firstIndex(of: id) else { return 0 }
        return idx
    }

    private var currentIndex: Int { index(in: order) }

    private func current(in order: [String]) -> BatchItem? {
        guard !order.isEmpty else { return nil }
        return store.item(withID: order[min(index(in: order), order.count - 1)])
    }

    private var current: BatchItem? { current(in: order) }

    var body: some View {
        let order = self.order
        let position = index(in: order)
        VStack(spacing: 0) {
            if let item = current(in: order) {
                HStack {
                    Text("\(position + 1) / \(order.count)").monospacedDigit()
                    Text(item.id).font(.headline)
                    Label(item.verdict.rawValue, systemImage: item.verdict.symbol).font(.caption).bold()
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(color(item.verdict).opacity(0.25), in: Capsule())
                        .foregroundStyle(color(item.verdict))
                    if !item.rejectReasons.isEmpty {
                        Text(item.rejectReasons.map(BatchStore.reasonLabel).joined(separator: ", ")).font(.caption).foregroundStyle(AppPalette.reject)
                    }
                    if let exif = item.exif {
                        Text(exif.summary).font(.caption).monospacedDigit().foregroundStyle(AppPalette.secondary)
                    }
                    // 连拍里的第几张：审到连拍时知道前后还有几张同一瞬间的；点一下（或按 C）去挑这一场。
                    if let position = burstPosition(item) {
                        Button { onPickTake(item.id) } label: {
                            Label(position + " · 挑选 (C)", systemImage: "rectangle.stack")
                                .font(.caption).monospacedDigit()
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(AppPalette.secondary)
                        .help("这张是连拍里的一张：去连拍挑选把这一场并排比一遍 (C)")
                    }
                    Spacer()
                    if skipping, position == order.count - 1 {
                        let skipped = orderIDs.count - order.count
                        if skipped > 0 {
                            Text("留下的看完了 · 另有 \(skipped) 张废片跳过了").font(.caption).foregroundStyle(AppPalette.warning)
                        }
                    }
                    Toggle("跳过废片", isOn: $skipRejects)
                        .toggleStyle(.checkbox).font(.caption)
                        .help("最后一遍过留下的时不走进废片区。要审废片（找误杀）就关掉，或在网格里筛选「废片」再按 F")
                    Text("1精选 2可用 3废片(自动下一张) · 0恢复 · Z放大 · ⌘Z撤销 · ←/→ · Esc退出")
                        .hintText()
                        .lineLimit(1).truncationMode(.tail)
                        .layoutPriority(-1)
                    Button(zoom.on ? "适应窗口" : "放大 (Z)") { toggleZoom(item) }
                        .help("放大到 100%，落在主脸上 (Z)；放大着翻页、判完自动下一张都保持放大")
                    // 不再灰着（UX-06）：没放大时点它 = 先放大再开。
                    Toggle("对焦高亮 (P)", isOn: Binding(get: { focusPeak }, set: { setFocusPeak($0) }))
                        .toggleStyle(.button)
                        .help("100% 视图上红色标出合焦区域 (P)；没放大时先放大")
                    Button("撤销") { store.undoLastOverride() }
                        .keyboardShortcut("z", modifiers: .command)
                        .disabled(!store.canUndoOverride)
                    Button("退出") { exitOrUnzoom() }
                        .keyboardShortcut(.escape, modifiers: [])
                }
                .padding(8)
                // 顶栏、判决行、胶片条是主题的栏（和检视器同一级）。以前三条都没有底色，露的是窗口的系统灰：
                // 五套深色一模一样（#383838），纯黑下是两道灰框（TA-01）。照片区照旧是黑的。
                .background(AppPalette.bar)

                if zoom.on, let full = zoom.image(for: item.decodePath) {
                    // 一张照片一个 ZoomPane（.id）：同一个滚动视图换图时，联动会按上一张的人脸算偏移（ViewerZoom）。
                    ZoomPane(image: full, entry: zoom.entry,
                             faceBbox: item.faceBbox,
                             boxColor: item.dynamicEyeClosed == true ? .systemRed : .systemYellow,
                             focusMask: focusPeak && focusMask?.key == item.decodePath ? focusMask?.image : nil,
                             anchor: ViewerZoom.faceAnchor(item.faceBbox),
                             link: zoom.link)
                        .id(item.decodePath)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // 放大着判完自动下一张也要看得到判成了什么（以前一判就退出放大，提示画在适应窗口那张图上）。
                        .overlay(alignment: .top) { toastView }
                } else {
                    SharpImageView(previewPath: item.previewPath, decodePath: item.decodePath)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black)
                        // 右上角：这张里每个人的脸，带睁闭眼圈 —— 不用放大就能看眼睛。
                        .overlay(alignment: .topTrailing) { faceColumn(item) }
                        .overlay(alignment: .top) { toastView }
                        .overlay(alignment: .bottomLeading) {
                            if zoom.loading(item.decodePath) { ViewerDecodingBadge() }
                        }
                        .onTapGesture(count: 2) { zoom.enter(path: item.decodePath, next: upcomingPath(), entry: .hundred) }
                        .gesture(
                            MagnifyGesture().onEnded { value in
                                if value.magnification > 1.1 {
                                    zoom.enter(path: item.decodePath, next: upcomingPath(), entry: .hundred)
                                }
                            }
                        )
                }

                verdictBar(item)

                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        // Lazy: a plain HStack instantiated every photo in the
                        // shoot the moment review mode opened — 3000 cells each
                        // firing a decode at once, and each holding its NSImage
                        // in @State where the cache byte limits can't reclaim it.
                        LazyHStack(spacing: 6) {
                            ForEach(order, id: \.self) { memberID in
                                if let member = store.item(withID: memberID) {
                                // 边框永远是判决色，当前这张外面另加一圈 —— 以前当前张是 accent 蓝框，
                                // 和「可用」的蓝框分不清，也看不出当前这张是什么判决。这一圈画在胶片条的底上：
                                // 深色主题白、相纸墨色（以前写死白，相纸的浅栏上看不见，TA-03）。
                                ThumbnailView(path: member.previewPath, maxPixel: 256, fit: true)
                                    .frame(width: 72, height: 72)
                                    .background(Color(white: 0.10))
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(color(member.verdict), lineWidth: 2))
                                    .overlay {
                                        if member.id == item.id {
                                            RoundedRectangle(cornerRadius: 6).inset(by: -3)
                                                .stroke(AppPalette.ink, lineWidth: 2.5)
                                        }
                                    }
                                    .padding(.vertical, 3)
                                    .id(member.id)
                                    .onTapGesture { focusedID = member.id }
                                }
                            }
                        }
                        .padding(6)
                    }
                    .frame(height: 92)
                    .background(AppPalette.bar)
                    .onAppear {
                        // 从网格中间进来 / 接着上次的位置：胶片条一开始就停在这张上。
                        if let id = focusedID { DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) } }
                    }
                    .onChange(of: focusedID) {
                        if let id = focusedID { proxy.scrollTo(id) }
                    }
                }
            } else {
                Text("没有照片").frame(maxWidth: .infinity, maxHeight: .infinity)
                Button("退出") { reviewMode = false }.keyboardShortcut(.escape, modifiers: []).padding()
            }
        }
        .focusable()
        .focusEffectDisabled()
        .onAppear {
            // Resume where the last review session stopped — 3000 photos get
            // reviewed across evenings. An explicit grid focus wins.
            if focusedID == nil, let last = store.lastReviewedID, orderIDs.contains(last) {
                focusedID = last
            }
            // 从一张废片进来（网格焦点 / 上次停在一张废片上）：开着「跳过废片」就落到它后面第一张留下的
            // （到底绕回开头）。以前会落在顺序最末尾，一进来就亮「留下的看完了」，→ 也按不动。
            if skipping, let id = focusedID, store.item(withID: id)?.verdict == .reject,
               let idx = orderIDs.firstIndex(of: id) {
                let after = orderIDs[(idx + 1)...] + orderIDs[..<idx]
                focusedID = after.first { store.item(withID: $0)?.verdict != .reject } ?? id
            }
            if focusedID == nil || !orderIDs.contains(focusedID!) {
                focusedID = order.first
            }
            prefetchNeighbors()
            if AppRuntime.headless { SnapshotPreview.viewer = { describe() } }
        }
        .onChange(of: focusedID) {
            // 放大开着就保持（UX-01）：这张的原图解出来照同样的倍数落在主脸上，先显示适应窗口的图。
            zoom.show(current?.decodePath, next: upcomingPath())
            prefetchNeighbors()
        }
        .onDisappear {
            if let id = focusedID { store.saveReviewPosition(id) }
        }
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .onChange(of: focusPeak) { refreshFocusMask() }
        .onChange(of: zoom.full?.path) { refreshFocusMask() }
        .onKeyPress(characters: .init(charactersIn: "pP")) { press in
            guard press.modifiers.isSubset(of: [.shift, .capsLock]) else { return .ignored }
            setFocusPeak(!focusPeak)
            return .handled
        }
        .onKeyPress(characters: .init(charactersIn: "?")) { _ in
            showShortcuts.toggle()
            return .handled
        }
        // 无头（--review-ui --press）：按键从这里进来，走和上下这几个真按键同一段代码。界面运行时从不发。
        .onReceive(BatchPerf.keys) { headlessKey($0) }
        // C：这张在连拍里就去挑这一场。⌘C 放过去。
        .onKeyPress(characters: .init(charactersIn: "cC")) { press in
            guard press.modifiers.isSubset(of: [.shift, .capsLock]), let item = current,
                  burstPosition(item) != nil else { return .ignored }
            onPickTake(item.id)
            return .handled
        }
        .onKeyPress(characters: .init(charactersIn: "zZ")) { press in
            // Bare Z only: ⌘Z is the undo shortcut on the button above and
            // must not also toggle the zoom.
            guard press.modifiers.isSubset(of: [.shift, .capsLock]) else { return .ignored }
            if let item = current { toggleZoom(item) }
            return .handled
        }
        // 只认按下：按住 3 会按键重复，一张接一张往下废（审查发现）。
        .onKeyPress(characters: .init(charactersIn: "1230"), phases: .down) { press in
            guard let item = current else { return .ignored }
            switch press.characters {
            case "1": apply(.pick, to: item)
            case "2": apply(.usable, to: item)
            case "3": apply(.reject, to: item)
            default: apply(nil, to: item)
            }
            return .handled
        }
    }

    /// Esc backs out one level at a time: zoom first, then review.
    private func exitOrUnzoom() {
        if zoom.on { zoom.off() } else { reviewMode = false }
    }

    /// 对焦高亮开关（按钮和 P 键）：没放大时打开 = 先放大再开（UX-06：以前按钮灰着、P 没放大时不响应）。
    private func setFocusPeak(_ on: Bool) {
        if on, !zoom.on, let item = current { toggleZoom(item) }
        focusPeak = on
    }

    /// 无头按键：和上面的真按键调同一个函数（离屏窗口收不到键盘，见 BatchPerf.keys）。
    private func headlessKey(_ key: String) {
        guard let item = current else { return }
        switch key {
        case "→": step(1)
        case "←": step(-1)
        case "z": toggleZoom(item)
        case "p": setFocusPeak(!focusPeak)
        case "esc": exitOrUnzoom()
        case "1": apply(.pick, to: item)
        case "2": apply(.usable, to: item)
        case "3": apply(.reject, to: item)
        case "0": apply(nil, to: item)
        default: print("--press：审片不认 \(key)")
        }
    }

    /// 无头打印：现在是哪张、放大开没开、原图是哪张的、对焦高亮。busy = 原图 / 遮罩还在算，等它。
    private func describe() -> (busy: Bool, text: String) {
        guard reviewMode else { return (false, "已退出审片") }
        let item = current
        let path = item?.decodePath
        let mask = focusMask.map { URL(fileURLWithPath: $0.key).deletingPathExtension().lastPathComponent } ?? "无"
        // 拆开写（CI 的 Swift 6.1.2 类型检查碰到一长串 ?? / 三元 / + 会慢）。
        var hasFull = false
        if let path { hasFull = zoom.image(for: path) != nil }
        let maskPending: Bool = focusPeak && hasFull && focusMask?.key != path
        let shown: String = focusedID ?? "无"
        let verdict: String = item?.verdict.rawValue ?? "-"
        let peak: String = focusPeak ? "开" : "关"
        let text: String = "审片 \(shown) · 判决 \(verdict) · " + zoom.summary(for: path) + " · 对焦高亮 \(peak)（遮罩 \(mask)）"
        return (!zoom.settled || maskPending, text)
    }

    /// 判一张：按键和下面那排按钮走同一条路 —— 写判决、闪提示、判了（不是恢复）就自动下一张。
    private func apply(_ verdict: Verdict?, to item: BatchItem) {
        store.setOverride(item.id, verdict)
        if let now = store.item(withID: item.id) {
            // 提示条是黑胶囊压在照片上：字用照片上的亮色（相纸压深过的判决色在黑底上 1.8:1，TA-08）。
            showToast(verdict != nil ? "\(now.verdict.rawValue) · \(item.id)" : "恢复自动 → \(now.verdict.rawValue) · \(item.id)",
                      symbol: now.verdict.symbol, color: now.verdict.onPhotoColor)
        }
        if verdict != nil { step(1, from: item.id) }  // tag-and-advance
    }

    /// 大图下面那排判决按钮：只用鼠标也能审（以前审片模式只认按键）。
    private func verdictBar(_ item: BatchItem) -> some View {
        HStack(spacing: 8) {
            ForEach([(Verdict.pick, "1"), (.usable, "2"), (.reject, "3")], id: \.0) { verdict, key in
                let on = item.verdict == verdict
                // 只认单击：判完会自动翻到下一张，双击的第二下会判到下一张上。
                Button { if !ClickGuard.isRepeatClick { apply(verdict, to: item) } } label: {
                    Label("\(verdict.rawValue)  \(key)", systemImage: verdict.symbol)
                        .font(.callout.bold())
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(on ? verdict.color.opacity(0.85) : verdict.color.opacity(0.15), in: Capsule())
                        .foregroundStyle(on ? AppPalette.onVerdict : verdict.color)
                }
                .buttonStyle(.plain)
                .help("\(verdict.rawValue) (\(key))，判完自动下一张")
            }
            Button { apply(nil, to: item) } label: {
                Text("恢复自动  0").font(.callout)
                    .padding(.horizontal, 12).padding(.vertical, 4)
                    .background(AppPalette.ink.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(store.overrides[item.id] == nil)
            .help("去掉人工改判，回到按滑杆算的判决 (0)")
            Button { showShortcuts.toggle() } label: { Image(systemName: "keyboard") }
                .buttonStyle(.plain)
                .foregroundStyle(AppPalette.secondary)
                .help("快捷键一览 (?)")
                .popover(isPresented: $showShortcuts, arrowEdge: .bottom) { ShortcutsPanel() }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(AppPalette.bar)
    }

    private func refreshFocusMask() {
        guard focusPeak, zoom.on, let item = current, let full = zoom.image(for: item.decodePath) else { return }
        let key = item.decodePath
        if focusMask?.key == key { return }
        Task.detached(priority: .userInitiated) {
            let mask = FocusMask.compute(from: full, key: key)
            await MainActor.run {
                guard let mask, focusedID == item.id else { return }
                focusMask = (key, mask)
            }
        }
    }

    /// Z / 按钮：放大开 ↔ 关。解码期间可能已经翻页了：ViewerZoom 里解好的图带着路径，只给那一张用 —— 否则放大的是
    /// 上一张，而数字键判在这一张。同一张只解一份（连按 Z、预解还没完就翻到了都不会并发解两次，FullResCache.image）。
    private func toggleZoom(_ item: BatchItem) {
        zoom.toggle(path: item.decodePath, next: upcomingPath())
    }

    /// 接着可能翻到的那张（上一次翻的方向，跳过废片照样跳）：放大开着时预解它的原图。
    private func upcomingPath() -> String? {
        let order = self.order
        let next = index(in: order) + direction
        guard order.indices.contains(next) else { return nil }
        return store.item(withID: order[next])?.decodePath
    }

    private func step(_ delta: Int) {
        let order = self.order
        let next = index(in: order) + delta
        if order.indices.contains(next) {
            direction = delta
            focusedID = order[next]
        }
    }

    /// 按完判决往下翻：按「判之前」的位置找下一张 —— 开着「跳过废片」时刚判成废片的这张会从顺序里
    /// 退出去，再按它现在的下标找就会跳过一张。
    private func step(_ delta: Int, from id: String) {
        guard let idx = orderIDs.firstIndex(of: id) else { step(delta); return }
        var i = idx + delta
        let skip = skipping
        while orderIDs.indices.contains(i) {
            if !skip || store.item(withID: orderIDs[i])?.verdict != .reject {
                direction = delta
                focusedID = orderIDs[i]
                return
            }
            i += delta
        }
    }

    /// 连拍里的第几张（单张不显示）。
    private func burstPosition(_ item: BatchItem) -> String? {
        let members = store.members(ofTake: item.take)
        guard members.count > 1, let idx = members.firstIndex(where: { $0.id == item.id }) else { return nil }
        return "场 \(item.take) · 第 \(idx + 1)/\(members.count) 张"
    }

    /// 一列人脸（从左到右排），带睁闭眼圈；没脸不画。照片两侧的黑边够宽（竖片）就放进右边黑边、放大到 220–260pt，
    /// 不然（横片、窄窗口）照旧盖在右上角、76pt（GP-02，尺寸见 closeupLayout）。
    @ViewBuilder
    private func faceColumn(_ item: BatchItem) -> some View {
        let faces = item.faces.filter { $0.bbox.count == 4 }
            .sorted { ($0.bbox[0] + $0.bbox[2]) < ($1.bbox[0] + $1.bbox[2]) }
        if !faces.isEmpty {
            GeometryReader { geo in
                let layout = Self.closeupLayout(pane: geo.size, aspect: PreviewAspect.ratio(item.previewPath),
                                                faces: faces.count)
                VStack(spacing: 6) {
                    // 按「这张照片 + 第几张脸」认格子：只按下标的话翻页时复用同一个格子，新照片底下先挂着上一张的脸。
                    ForEach(Array(faces.prefix(4).enumerated()), id: \.offset) { offset, face in
                        FaceCropView(previewPath: item.previewPath, decodePath: item.decodePath, face: face,
                                     size: layout.size)
                            .id("\(item.id)#\(offset)")
                    }
                    if faces.count > 4 {
                        // 压在照片区的黑底上：不跟外观走（相纸下 .secondary 是黑字，黑上加黑，复核补充 2）。
                        Text("+\(faces.count - 4)").font(.caption).foregroundStyle(OnPhotoPalette.secondaryText)
                    }
                }
                .padding(6)
                .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                // 黑边里：在右边黑边里横着居中；角上：离边 10pt。
                .frame(width: layout.inSideBar ? layout.side : nil)
                .padding(.top, 10)
                .padding(.trailing, layout.inSideBar ? 0 : 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
            .allowsHitTesting(false)
        }
    }

    /// 审片的人脸特写多大、放哪（纯函数，--viewer-zoom-selftest 测）。`pane` = 大图那一块（点），`aspect` = 照片宽 / 高。
    /// 照片按比例放在中间，两侧各留 `side` 宽的黑边。黑边放得下一列 ≥ 110pt 的特写就放进右边黑边（不再盖着照片），边长取
    /// 黑边宽、按张数分的高度、260 三者最小；放不下（横片、窄窗口）就是以前的样子：盖在右上角、76pt。
    /// 1440×900 的竖片：黑边约 476pt，一张脸 260、两张 260、四张约 165；横片黑边约 170 → 约 126pt。
    nonisolated static func closeupLayout(pane: CGSize, aspect: CGFloat, faces: Int) -> (size: CGFloat, side: CGFloat, inSideBar: Bool) {
        let n = CGFloat(max(1, min(4, faces)))
        let photoWidth: CGFloat = min(pane.width, pane.height * max(0.1, aspect))
        let side: CGFloat = max(0, (pane.width - photoWidth) / 2)
        // 一列的四周：外边 16、底衬 6 × 2；四张之外的「+N」一行另留 20。
        let byWidth: CGFloat = side - 16 * 2 - 12
        let rows: CGFloat = n + (faces > 4 ? 0.15 : 0)
        let byHeight: CGFloat = (pane.height - 10 - 16 - 12 - (n - 1) * 6) / rows
        let size: CGFloat = min(260, byWidth, byHeight).rounded(.down)
        guard size >= 110 else { return (76, side, false) }
        return (size, side, true)
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            Label(toast.text, systemImage: toast.symbol)
                .font(.callout.bold())
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Color.black.opacity(0.7), in: Capsule())
                .overlay(Capsule().stroke(toast.color.opacity(0.8), lineWidth: 1.5))
                .foregroundStyle(toast.color)
                .padding(.top, 14)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }

    private func showToast(_ text: String, symbol: String, color: Color) {
        let token = (toast?.token ?? 0) + 1
        withAnimation(.easeOut(duration: 0.12)) { toast = (text, symbol, color, token) }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1100))
            guard toast?.token == token else { return }
            withAnimation(.easeIn(duration: 0.25)) { toast = nil }
        }
    }

    /// Warm the 1600px decode of the neighbors while the current photo is on
    /// screen — advancing with → hits the cache instead of a visible decode.
    private func prefetchNeighbors() {
        let order = self.order
        let idx = index(in: order)
        let display = FitCache.expectedEdge
        let sharp = FitCache.prefetchSharp
        for offset in [1, -1, 2] {
            let n = idx + offset
            guard order.indices.contains(n), let neighbor = store.item(withID: order[n]) else { continue }
            // 预取的是 SharpImageView 要换上去的那张清晰版（同一个解码尺寸，连锐化成品一起），翻到时直接命中缓存。
            let path = neighbor.decodePath
            Task.detached(priority: .utility) {
                await FitCache.prefetch(path: path, display: display, sharp: sharp)
            }
        }
    }

    private func color(_ v: Verdict) -> Color { v.color }
}
