import Foundation
import SwiftUI
import AppKit
import CryptoKit
import ImageIO

/// 拼图 tab 的状态：项目文档、选中、备选版式、撤销、预览、模板、导出、按场次存盘。
/// 渲染本身在 CollageRender，版式在 CollageLayout —— 这里只做编排和撤销。
@MainActor
final class CollageStore: ObservableObject {

    // MARK: - 文档

    /// 每改一次（包括 `project.pages[i].root = …` 这种原地改）都作废派生缓存（photoMap、用过的照片、几何、角标）。
    @Published private(set) var project = CollageProject() {
        didSet {
            projectRevision &+= 1
            derived = Derived()
            // 封面没了（撤销到做封面之前、去掉封面）或者切回单张：退出封面编辑。
            if editingCover, project.bookCover == nil || project.mode != .album { editingCover = false }
        }
    }
    /// 工程改了几次（只增）：派生缓存、画布角标按它认。
    private(set) var projectRevision = 0
    /// 按工程现算、现在缓存起来的（以前每问一次就现算一次：托盘每一格建一遍「用过的照片」集合，
    /// 叠加层每一格重建一遍 photoMap、重算一遍整页几何）。工程一改就整个清掉。
    private struct Derived {
        var photoMap: [String: CollagePhotoRef]?
        var used: Set<String>?
        var usage: [String: Int]?
        var geometry: (page: Int, value: CollageLayout.Geometry)?
        /// waiting：这一份是按普通取景算的那几格的照片（封面取景、人物挡字，蒙版那时还没算好）。
        var badges: (key: BadgeKey, value: [[Int]: CollageCanvasBadge], waiting: [CollagePhotoRef])?
        /// 正文放不下的文字图层（和 badges 一起算）。
        var overflowItems: Set<UUID> = []
        /// 和现在一模一样的那几个方案的 id（nil = 还没算）。
        var currentVariants: Set<String>?
    }
    private var derived = Derived()
    /// 角标缓存的键：工程、页、选中（路人只标选中的那一格）、路人信息和蒙版的版本。
    private struct BadgeKey: Equatable {
        var page: Int
        var selection: [Int]?
        var hintsVersion: Int
        var masksVersion: Int
    }
    @Published var pageIndex = 0 {
        didSet {
            // 挪跨页（movePages、deletePages）以后跟着当前这一页换下标：还是同一页，选中、备选、裁切都留着，也不算离开封面。
            guard pageIndex != oldValue, !pageIndexFollowsPage else { return }
            // 换到哪个跨页都不再编辑封面（跨页条上点卡片、⌘← ⌘→）。
            if editingCover { editingCover = false }
            finishCropEditForNavigation()
            selection = nil
            selectedItem = nil
            clearAlternatives()
            setNeedsRender()
        }
    }
    /// 只在 followCurrentPage 里设：pageIndex 改了、可当前页还是同一页（只是挪了位置），didSet 不清选中。
    private var pageIndexFollowsPage = false
    /// 选中的格子（当前页的叶子路径）。和选中的图层互斥。
    @Published var selection: [Int]? {
        didSet {
            if selection != nil, selectedItem != nil { selectedItem = nil }
            // 换了格子：从这张照片的第一个字块（刊头）编起。
            if selection != oldValue, overlayIndex != 0 { overlayIndex = 0 }
        }
    }
    /// 选中的照片上正在编辑第几个字块（0 = 刊头 / 唯一那个）：检视器的字块列表、画布上拖哪一个。
    @Published var overlayIndex = 0
    /// 选中的自由图层（相纸、胶带、手写字）。
    @Published var selectedItem: UUID? {
        didSet { if selectedItem != nil, selection != nil { selection = nil } }
    }
    /// 自动排版出网格还是散落版（单张拼图；存进全局设置）。
    @Published private(set) var layoutStyle: LayoutStyle = .grid

    enum LayoutStyle: String, Codable, CaseIterable {
        case grid, scatter

        var label: String { self == .grid ? "网格" : "散落" }
    }
    /// 双击进入的裁切模式：拖动平移、捏合/滑杆缩放。
    @Published var cropEditing = false
    /// 暗房开着（CollageDarkroom）：拼图页整页换成暗房工作台，nil = 平常的拼图页。不存盘。
    @Published private(set) var darkroom: CollageDarkroom?
    /// 正在连续编辑（拖缝、拖字、拖图层）：beginContinuousEdit +1、endContinuousEdit −1，最低 0。
    /// 实时桥据此等用户松手再落 AI 的改动（§9.6b 的 continuous_edit）；以前「正在拖」没有任何可查的状态。
    @Published private(set) var continuousEditDepth = 0
    /// 画布上正在拖动 / 捏合（CollageCanvasView 写，实时桥读，§9.6b 的 dragging）。不发布：界面不跟着它重画。
    var liveCanvasDragging = false
    @Published var showGuides = true

    // MARK: - 备选版式

    @Published private(set) var alternatives: [CollageLayout.Scored] = []
    @Published private(set) var alternativeThumbs: [NSImage] = []
    /// 画布上现在是第几版；-1 = 不在这一排里（右键「从备选里去掉」拿掉的正是现在这一版）。
    @Published private(set) var alternativeIndex = 0
    @Published private(set) var isSolving = false
    private var solveSeed: UInt64 = 7
    /// 备选属于哪一页：页换了（删页、撤销、切页）就作废，别把别页的版套到这一页。
    private var alternativesPageID: UUID?
    /// 散落版备选用的参数（套用备选时写进页面，下次「换一批」接着用）。
    private var alternativesScatter: CollageScatterSpec?
    /// 备选是哪一批：每出一批、清空一次 +1；缩略图渲完记下自己是哪一批的。去掉一版要两排一起删，缩略图还是上一批的
    /// （新一批刚出来、缩略图还在渲）时不能删，删了下标就对不上。
    private var alternativesBatch = 0
    private var thumbsBatch = -1
    /// 每次求解 +1：后发先至时只认最新的那一次。
    private var solveGeneration = 0
    /// 同步落下、在后台精排的那几次（挪照片、加照片、「拼图 (N)」分跨页）：各有各的号，不走 solveGeneration（见 refinePages）。
    private var pendingRefines: Set<Int> = []
    private var refineSerial = 0
    /// 换场次、自检整份换工程时 +1：还没回来的精排落不到新工程上，也不让命令行 / 自检一直等它。
    private var refineEpoch = 0
    /// 每次换场次换一个：后台任务（导入、编排、求解）回来时场次变了就丢弃结果。
    private var sessionToken = UUID()
    /// 只有测试宿主（--live-host 的 test.delay_next）会设：下一次一键成套算完以后、落地之前多等几秒，
    /// 好在这期间模拟用户切场次 / 改版式（§9.8.2 第 25 条）。GUI 和命令行永远是 0。
    var testKitLandingDelay: Double = 0
    /// 自检（--collage-export-selftest）：导出时这几页（从 0 起）当成渲染失败，测缺页不出 PDF。GUI 和命令行永远是空的。
    var testExportFailPages: Set<Int> = []
    /// 自检：相册 PNG / TIFF 导出时这几页（从 0 起）的跨页文件照常写出，PDF 用的那份 JPEG 当成编不出来（writePage 里
    /// pdfEncode 那一刻），测失败提示不说「没写出来」。GUI 和命令行永远是空的。
    var testExportFailPDFEncodePages: Set<Int> = []
    /// 自检：导出前检查、导出时这几张（照片 id）当成原图读不了（检查报「原图读不了」；导出照实渲，记账里补成用了预览图）。
    /// nil = 查盘（GUI 和命令行永远是 nil）。
    var testUnreadableOriginals: Set<String>?
    /// 自检：导出封面时封面那一页当成渲染失败。GUI 和命令行永远是 false。
    var testExportFailCover = false
    /// 导出同时渲几页，盖过按内存定的（exportLanes）：自检、命令行 ops 的 exportlanes:N（量并行前后用）。GUI 永远是 nil。
    var exportLanesOverride: Int?
    /// 自检：记导出每页什么时候开始、结束、同时最多几页在渲，让指定的页先睡一会儿（完成顺序和页序对不上）。GUI 和命令行永远是 nil。
    var testExportProbe: CollageExportProbe?
    /// 「书脊是估的」整本导出时问过、用户点了「仍然导出」的那一版（封面 id、页数、估算用的纸厚板厚）：这几样没变就不再问
    /// （优化分析 A4：问一次，不是每次导出都弹）。不存盘：下次打开再导还会问一次。
    private var estimatedSpineAsked: String?
    /// 进入裁切模式时不急着记撤销：第一次真的挪动/缩放才记，双击一下再 Esc 不留空步。
    private var cropUndoPending = false

    // MARK: - 预览

    /// 预览大图、各种缩略图各自成对象（CollageThumbs.swift）：只有显示它们的那块界面订阅。
    let previewState = CollagePreviewState()
    let thumbs = CollageThumbs()
    /// 托盘的选中和筛选（CollageTrayState.swift）：只有托盘订阅。
    let tray = CollageTrayState()
    /// 左栏 / 右栏的页签、「去那儿」（CollageNav.swift）：只有检视器、左栏、顶栏的「导出 ▾」订阅。
    let nav = CollageNav()
    /// 相册界面状态（整本概览、跨页条拖动，CollageAlbumUI.swift）：只有跨页条、画布区、概览订阅。
    let albumUI = CollageAlbumUI()
    /// 两边的栏（收起 / 宽度）、画布缩放、托盘缩略图大小这些视图偏好（CollageWorkspace.swift）。
    let workspace = CollageWorkspace()
    var preview: NSImage? { previewState.image }
    /// 相册跨页条的缩略图（按页 id）。
    var pageThumbs: [UUID: NSImage] { thumbs.pages }
    private var thumbTask: Task<Void, Never>?
    /// 每页缩略图渲的时候用的键：这一页、整个工程（除了别的页）、页码、路人信息和蒙版的版本。没变的页不重渲。
    private var pageThumbKeys: [UUID: Int] = [:]
    /// 暗房开着时要渲的页条、方案缩略图先攒着（schedulePageThumbs），关暗房补。
    private var thumbsDeferred = false
    /// 方案栏：最近一次存成 / 切到的那个方案（描边；现在的样子和它不一样了标「改过」）。不存盘，换场次清掉。
    @Published private(set) var activeVariantID: String?
    /// 方案缩略图按方案存的那一版认键（不跟路人信息的版本走：每算好一张照片的路人信息不该把三十个方案全重渲一遍）；
    /// 渲的时候还有照片没算好路人信息的不记键，下次再渲。
    private var variantThumbKeys: [String: Int] = [:]
    /// 渲出来不完整（路人信息没算好、缺照片）的方案缩略图：当时的键和路人信息的版本。版本没变就不重渲。
    private var variantThumbTried: [String: (key: Int, hints: Int)] = [:]
    private var variantThumbTask: Task<Void, Never>?
    /// 一场最多存几个方案：每个方案是一整份工程，相册几十个跨页，collage.json 和撤销栈都跟着涨。
    nonisolated static let maxVariants = 30
    /// 预览图对应的画布缩放（预览像素 / 成品像素）。
    var previewScale: Double { previewState.scale }
    private var viewportPixels = CGSize(width: 1200, height: 900)
    private var renderTask: Task<Void, Never>?
    private var renderDirty = false
    /// 暗房开着时实时桥要了一张预览（previewSettled）、还没渲：渲染循环在暗房开着时只为它渲一张，渲完就停。
    private var renderRequested = false

    // MARK: - 视觉信息 / 模板 / 撤销

    private(set) var hints: [String: CollageCrop.Hints] = [:]
    /// 路人/主体算完一批就 +1：模板缩略图等着它重渲（裁切要避路人）。
    @Published private(set) var hintsVersion = 0
    /// 主体蒙版预热完一批就 +1（检视器的「刊名被挡」读数跟着刷新）。渲染自己同步拿蒙版，不等它。
    @Published private(set) var masksVersion = 0
    /// 色调样张（这一页的主图套每个色调）。
    var lookThumbs: [CollageLook: NSImage] { thumbs.looks }
    private var lookThumbKey = ""
    /// 风格预设样张（这一页套每个预设的样子；按预设 key）。
    var styleThumbs: [String: NSImage] { thumbs.styles }
    private var styleThumbKey = ""
    private var styleThumbTask: Task<Void, Never>?
    private var hintTask: Task<Void, Never>?
    /// 还没跑完的路人信息批次（每次 computeHints 一批，跑完、作废都减一）。
    private var hintRunsPending = 0
    /// 主体蒙版预热（路人信息那一批抄完之后另起一个任务，一批接一批）：新的路人信息不用等它。
    private var maskTask: Task<Void, Never>?
    private var maskRunsPending = 0
    /// 路人信息（和蒙版预热）还在后台算：命令行出图、排版前等它归零 —— 不然算到第几张就用第几张的，出图跟着机器
    /// 快慢变（蒙版的头顶、覆盖率会抄进 Hints，挑主图看它）。
    var hintsPending: Bool { hintRunsPending > 0 || maskRunsPending > 0 }
    @Published private(set) var userTemplates: [CollageTemplate] = []
    /// 模板库缩略图（按模板名；用托盘里的照片现套现渲）。
    var templateThumbs: [String: NSImage] { thumbs.templates }
    private var templateThumbTask: Task<Void, Never>?
    /// 每个模板缩略图渲的时候用的键（照片、模板内容、用到的样式和画布）：键没变就不重渲。
    private var templateThumbKeys: [String: String] = [:]
    /// 模板缩略图还在后台渲（命令行脚本等它渲完再核对）。
    private(set) var templateThumbsBusy = false

    private var undoStack: [CollageProject] = []
    private var redoStack: [CollageProject] = []
    private var lastUndoPush = Date.distantPast
    private var lastPushCoalesced = false
    /// 上一次合并的是哪一项（pushUndo 的 key）：换了一项就新开一步。
    private var lastCoalesceKey: AnyHashable?
    /// 几样改动合成一步撤销的期间（见 asOneUndoStep）：开头已经记过一步，这期间的 pushUndo 都不再记。
    private var undoGroupOpen = false
    /// 真记进撤销栈的次数（合并掉的、组里压住的不算）：不另记撤销的求解落下来时，看发起之后又记过几步。
    /// 只增不减（栈满丢掉最旧的也不回退）：实时桥的 app_undo 拿它判断 AI 那一步之后用户又改过没有（§9.3）。
    private(set) var undoPushes = 0
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    /// 撤销栈深度（命令行脚本核对「一次操作记一步」用）。
    var undoDepth: Int { undoStack.count }

    // MARK: - 导出 / 提示

    struct ExportOptions: Codable, Equatable {
        var format: CollageExport.Format = .jpeg
        var quality: Double = 0.93
        var pdf = true
        var cropMarks = true
        var outputPath: String?
        /// 清晰度：1 = 标准（画布的平台尺寸）、2 / 3 倍 = 版式不变、像素按倍数放大。这张画布上实际用几倍见 exportScale。
        var scale = 1
        // 「导出带水印」不在这里：它跟着拼图存（CollageWatermark.exportEnabled）。全局的一关，之后每个拼图
        // 都是预览有水印、导出没有。以前存过的 state.json 里那个 watermark 键读的时候直接忽略。

        init() {}

        /// 逐字段容错：哪个键缺了、坏了只丢它自己，输出目录、格式、质量不会因此全丢。
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = ExportOptions()
            format = (try? c.decodeIfPresent(CollageExport.Format.self, forKey: .format)) ?? nil ?? d.format
            quality = (try? c.decodeIfPresent(Double.self, forKey: .quality)) ?? nil ?? d.quality
            pdf = (try? c.decodeIfPresent(Bool.self, forKey: .pdf)) ?? nil ?? d.pdf
            cropMarks = (try? c.decodeIfPresent(Bool.self, forKey: .cropMarks)) ?? nil ?? d.cropMarks
            outputPath = (try? c.decodeIfPresent(String.self, forKey: .outputPath)) ?? nil
            scale = min(3, max(1, (try? c.decodeIfPresent(Int.self, forKey: .scale)) ?? nil ?? d.scale))
        }
    }

    /// 社交尺寸放大以后整张最多这么多像素：3 倍的九宫格 9720² ≈ 94MP，一张 RGBA 位图就 380MB，渲染时还有
    /// 调色的中间图；5000 万像素以内是 200MB 上下。九宫格、轮播因此最多 2 倍，其余社交画布都能到 3 倍。
    nonisolated static let exportScaleMaxPixels = 50_000_000

    /// 这张画布最多能放大几倍（1…3）。印刷画布（≥150 dpi：A4、相册跨页）本来就按 300 dpi 出成品尺寸，永远 1 倍。
    nonisolated static func maxExportScale(_ canvas: CollageCanvas) -> Int {
        guard !canvas.isPrint else { return 1 }
        let full = Double(max(1, canvas.width + canvas.bleed * 2)) * Double(max(1, canvas.height + canvas.bleed * 2))
        let fit = Int((Double(exportScaleMaxPixels) / full).squareRoot())
        return min(3, max(1, fit))
    }

    /// 这次导出实际用几倍：选的倍数，超过这张画布放得下的就降下来。导出按钮、面板上的尺寸说明、
    /// 命令行 renderexport 都走这一个。原图不够大的照片会被放大（不比标准的更糊，只是不会更清楚）。
    nonisolated static func exportScale(canvas: CollageCanvas, options: ExportOptions) -> Int {
        min(max(1, options.scale), maxExportScale(canvas))
    }

    /// 导出同时渲几页（优化分析 2026-11-18 PP-03）：以前一页渲完、写完才开下一页，16 核只用 1 核（并行度 0.97）。
    /// 按内存定、不按核数：一个 30×30cm 跨页渲染时峰值 1.0–1.4 GB（解原图、转正、调色的中间图），胶片色调再 +1.2 GB。
    /// 内存 < 12 GB 照旧一页一页来；< 32 GB 两页；再大三页（每页本身基本是单线程，再多吃不满的是解码器和内存带宽）。
    nonisolated static func exportLanes(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        let gb = physicalMemory >> 30
        if gb < 12 { return 1 }
        return gb < 32 ? 2 : 3
    }

    @Published var exportOptions = ExportOptions() {
        didSet {
            scheduleStateSave()
            if !restoringExportFolder, oldValue.outputPath != exportOptions.outputPath {
                rememberExportFolder(exportOptions.outputPath)
            }
        }
    }
    /// 导出目录按场次记（优化分析第二轮 15）：以前全局只记一个，给 B 客户导出默认进 A 客户的文件夹。
    /// 升级前全局记着的那个：原样留在 state.json（老版本照样读得到），新版里导成过一次就不再用它。
    private var legacyOutputPath: String?
    private var legacyOutputRetired = false
    private var restoringExportFolder = false
    /// 这一场选过导出目录没有（选了「用默认」也算）。
    private var sessionHasExportFolder = false
    /// 导出的文件名（不带扩展名）；空 = 导出那一刻的时间，精确到秒。每次导出自己填，不存盘。
    @Published var exportName = ""
    @Published private(set) var isExporting = false
    @Published private(set) var progressText = ""
    @Published private(set) var progressFraction: Double?
    /// 一设上就记进状态栏提示的历史和持久日志（ErrorHistory，审查 D03）。
    @Published var lastError: String? { didSet { ErrorHistory.shared.record(lastError, source: .collage) } }
    /// 导出按钮要先问一句的话（导出前检查里有「拦」的：空照片格、放大超过 150%、页数不合规……，见 exportConfirmation）：
    /// 界面弹确认框，点「仍然导出」= export(confirmed: true)。nil = 不用问。
    @Published var exportConfirm: String?
    /// 确认框的标题，和 exportConfirm 一起设（只有空照片格时还是以前那句「有空照片格，仍要导出吗？」）。
    private(set) var exportConfirmTitle = "有空照片格，仍要导出吗？"
    /// 「导出 ▾」里的范围（只对相册）：全部 / 当前跨页 / 自定义「1-3, 7」。不存盘（同 exportName，每次导出自己选）。
    @Published var exportRange: CollageExportRange = .all
    /// 「存成规格…」存的印厂规格（全局：state.json 的 printSpecs，跟模板、默认样式放一起）。
    @Published private(set) var userPrintSpecs: [CollagePrintSpec] = []
    @Published private(set) var notice: String?
    @Published private(set) var busyText: String?
    /// 相册去重拿掉的照片（可以一键加回）。
    @Published private(set) var albumDropped: [CollagePhotoRef] = [] {
        didSet { albumDroppedIDs = Set(albumDropped.map(\.id)) }
    }
    /// 同上，只要 id（托盘每格标「相似」看它，以前每格把整个数组比一遍）。
    private(set) var albumDroppedIDs: Set<String> = []
    private var exportCancelled = false
    private var noticeTask: Task<Void, Never>?

    // MARK: - 持久化

    private let stateDir: URL
    private var projectURL: URL?
    /// 这个工程的原件读不出来、或者解不开又挪不开（审查 S02b）：这次 attach 期间不存盘，免得拿空工程把它盖掉。
    private var projectSaveRefused: String?
    /// 这次 attach 时工程没读进来（读不出来、解不开 —— 原件还在原处或挪成了 .corrupt，内存里是空工程）：说不清哪些照片
    /// 用在拼图里，批量页「废片移到废纸篓」默认一张都不移（AppModel.collageInUseSource 带过去）。nil = 读进来了 / 新工程。
    private(set) var projectLoadProblem: String?
    /// 拒存（projectSaveRefused）以后又改过、到了该存的时候没存：改动只在内存里。
    private var projectRefusedEdits = false
    /// 这一场的拼图原件读不出来、这次打开以后又改过（改动只在内存里，还没到点存的那一次也算）：批量页切场次前一起问
    /// （AppModel 接到 BatchStore.collageHasRefusedEdits）。每次存盘都会再报一遍 lastError，可切场次以前不拦也不问。
    var hasRefusedEdits: Bool { projectSaveRefused != nil && (projectRefusedEdits || projectSaveTask != nil) }
    /// 这次 attach 以后第一次保存前留过 <工程>.bak 没有（照 LabelStore 的 backedUpSinceLoad）。
    private var projectBackedUp = false
    /// 最近一次写 collage.json 的结果（实时桥的写工具回 persisted，审查 S01b）：存盘队列上写完当场记下。
    private let projectWriteResult = CollageWriteResult()
    private(set) var photoDir: URL?
    private var projectSaveTask: Task<Void, Never>?
    private var stateSaveTask: Task<Void, Never>?
    private var terminateObserver: NSObjectProtocol?
    private var analysisObserver: NSObjectProtocol?
    private var sourceObserver: NSObjectProtocol?
    /// 批量页（attach 时给）：托盘里批量页照片的判决、场、名次跟着它刷新；一键成套从它拿这一场的全部照片
    /// （印样要废片和整场的帧）。弱引用：两边都是整个 app 一份。
    private(set) weak var batch: BatchStore?

    init(dataDir: URL) {
        stateDir = dataDir.appendingPathComponent("collage")
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        // 签名存的绝对路径找不到时，渲染按 sha1 到这里找副本（渲染在后台线程，先于任何渲染设好）。
        CollageWatermarks.setAssetsDir(stateDir.appendingPathComponent("assets"))
        loadState()
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushProjectSave()
                self?.flushStateSave()
            }
        }
        // 重新分析、重新判（VLM 复审、调阈值之后重载）：托盘里的判决、场、名次跟着换（只认同一个场次）。
        analysisObserver = NotificationCenter.default.addObserver(
            forName: .analysisDidFinish, object: nil, queue: .main
        ) { [weak self] note in
            // 重新分析重写过的预览（stalePaths）：解过的旧图也要丢掉，画布不然还是旧的。
            let rewritten = note.userInfo?["stalePaths"] as? [String] ?? []
            MainActor.assumeIsolated {
                self?.refreshFromBatch()
                self?.sourcesReplaced(rewritten)
            }
        }
        // 原图被覆盖保存过、预览刚重做（SourceRefresh）：丢掉旧图重画。
        sourceObserver = NotificationCenter.default.addObserver(
            forName: .sourcesReplaced, object: nil, queue: .main
        ) { [weak self] note in
            let paths = note.userInfo?["paths"] as? [String] ?? []
            MainActor.assumeIsolated { self?.sourcesReplaced(paths) }
        }
    }

    /// 这几个文件（预览、原图）换过内容：解过的图、算过的路人信息和取景决定都丢掉，尺寸跟着批量页记的换，重画。
    private func sourcesReplaced(_ paths: [String]) {
        let gone = Set(paths)
        let touched = project.photos.filter { gone.contains($0.path) }
        guard !touched.isEmpty else { return }
        CollageImages.cache.removeAllObjects()
        CollageCover.purge()
        CollageMasks.purgeMemory()
        CollageVision.forget(Array(gone))
        refreshFromBatch()
        for p in touched { hints.removeValue(forKey: p.id) }
        computeHints(for: project.photos)
        hintsVersion += 1
        setNeedsRender()
        schedulePageThumbs()
    }

    // MARK: - 派生

    /// 当前页；编辑封面时是封面那块（CollageBookCover.editPage：不在 pages 里，id 是封面的）。
    var page: CollagePage? {
        if editingCover, let cover = project.bookCover { return cover.editPage }
        return project.pages.indices.contains(pageIndex) ? project.pages[pageIndex] : nil
    }
    var root: CollageNode? { page?.root }

    var photoMap: [String: CollagePhotoRef] {
        if let cached = derived.photoMap { return cached }
        var map: [String: CollagePhotoRef] = [:]
        for p in project.photos where map[p.id] == nil { map[p.id] = p }
        derived.photoMap = map
        return map
    }

    var context: CollageLayout.Context {
        CollageLayout.Context(canvas: editCanvas, style: project.style, photos: photoMap, hints: hints, heroID: nil)
    }

    /// 排跨页用的（自动编排、换装订、挪到别的跨页 / 加进别的跨页、「拼图 (N)」分跨页）：永远是工程的跨页画布。
    /// context 在编辑封面时是封面那一页（半宽、没有中缝）：拿它排跨页，照片会跨中缝、比例按单页解完再拉到 2:1，
    /// 胶装的整版横图也照旧铺满（allowsCrossFold 在没有中缝的画布上恒为真）。审查发现：编辑封面时点「自动编排」就会这样。
    var spreadContext: CollageLayout.Context {
        CollageLayout.Context(canvas: project.canvas, style: project.style, photos: photoMap, hints: hints, heroID: nil)
    }

    /// 成品像素坐标里的几何（画布叠加层、拖缝、落点都用它）。散落版、印样没有格子。
    var geometry: CollageLayout.Geometry {
        // 编辑封面：键 -1（不和任何跨页撞），几何按封面那一页的画布算（坐标是封面那一页自己的，左上原点）。
        let key = editingCover ? -1 : pageIndex
        if let cached = derived.geometry, cached.page == key { return cached.value }
        let value: CollageLayout.Geometry
        if let root, !isFreeform, !isContactSheet {
            value = CollageLayout.pageGeometry(root, canvas: editCanvas, style: project.style)
        } else {
            value = CollageLayout.Geometry()
        }
        derived.geometry = (key, value)
        return value
    }

    var selectedCell: CollageCell? {
        guard let selection else { return nil }
        return root?.node(at: selection)?.cell
    }

    var isFreeform: Bool { page?.freeform ?? false }
    /// 这一页是印样 / 底片条（整页按片条画，没有格子可选、可拖）。
    var isContactSheet: Bool { page?.contactSheet != nil }
    var items: [CollageItem] { page?.items ?? [] }

    var selectedItemValue: CollageItem? {
        guard let id = selectedItem else { return nil }
        return page?.items.first { $0.id == id }
    }

    var usedPhotoIDs: Set<String> {
        if let cached = derived.used { return cached }
        let used = project.usedPhotoIDs
        derived.used = used
        return used
    }

    /// 每张照片上了几次（所有页的格子和自由图层加起来；没上的不在里面）。
    var photoUsage: [String: Int] {
        if let cached = derived.usage { return cached }
        var usage: [String: Int] = [:]
        for page in project.pages {
            for id in page.photoIDs { usage[id, default: 0] += 1 }
        }
        derived.usage = usage
        return usage
    }

    var isAlbum: Bool { project.mode == .album }

    /// 照片在这一格里实际画的区域（月洞门 = 正方形、相纸/胶片 = 框内），成品坐标。
    func photoArea(for frame: CollageLayout.Frame) -> CGRect {
        CollageCrop.photoArea(cell: frame.cell, rect: frame.rect.cgRect, style: project.style)
    }

    /// 当前页每格的取景（界面画人脸框、切脸警告用）—— 和渲染器同一个取景区域（封面取景、人物挡字的格子按
    /// CollageCover 的决定）。
    /// waitForMask = false（画布的角标、脸框：在 SwiftUI 的 body 里问）：封面取景、人物挡字、抠图格的蒙版还没算好
    /// （大托盘刚带进来、预热排在后面）就先按普通取景给，不在主线程上现跑 Vision（一张 35–270 ms）；蒙版算好
    /// masksVersion 一变，画布跟着刷新。
    func window(for frame: CollageLayout.Frame, waitForMask: Bool = true) -> CollageCrop.Window? {
        guard frame.cell.kind == .photo, let id = frame.cell.photoID, let photo = photoMap[id] else { return nil }
        let geo = geometry
        let framing = CollageLayout.effectiveFraming(path: frame.path, cell: frame.cell, in: geo.frames,
                                                     photos: photoMap, tight: project.style.tightSmallCells)
        if CollageCover.applies(to: frame.cell), waitForMask || CollageMasks.isSettled(photo),
           let decided = coverResolution(for: frame) {
            return decided.window
        }
        return CollageCrop.window(for: photo, cell: frame.cell, cellAspect: CollageCrop.aspect(of: photoArea(for: frame)),
                                  framing: framing, hints: hints[id])
    }

    /// 这一格的人物挡字 / 封面取景决定（检视器读数、取景都按它）；不走这一套的格子 = nil。
    func coverResolution(for frame: CollageLayout.Frame) -> CollageCover.Resolution? {
        guard frame.cell.kind == .photo, let page, let id = frame.cell.photoID else { return nil }
        let map = photoMap
        guard let photo = map[id] else { return nil }
        let ids = page.photoIDs
        let framing = CollageLayout.effectiveFraming(path: frame.path, cell: frame.cell, in: geometry.frames,
                                                     photos: map, tight: project.style.tightSmallCells)
        let project = CollageLooks.project(self.editProject, page: page)
        let vars = CollageTypeset.cellVariables(
            CollageTypeset.variables(project: project, root: page.root, photos: map, pagePhotoIDs: ids, pageID: page.id),
            photo: photo)
        let bg = CollageRender.backgroundColor(project: project, pagePhotoIDs: ids, photos: map)
        return CollageCover.resolve(cell: frame.cell, frameRect: frame.rect.cgRect, project: project, photo: photo,
                                    framing: framing, hints: hints[id], vars: vars, background: bg)
    }

    /// 压字能放的区域（照片实际画的区域 ∩ 月洞门、拱窗里面最大的矩形）：拖字按它换算位置 ——
    /// 和渲染器调的是同一个函数。
    func overlayArea(for frame: CollageLayout.Frame) -> CGRect {
        let map = photoMap
        let photo = frame.cell.photoID.flatMap { map[$0] }
        let framing = CollageLayout.effectiveFraming(path: frame.path, cell: frame.cell, in: geometry.frames,
                                                     photos: map, tight: project.style.tightSmallCells)
        return CollageRender.overlayGeometry(cell: frame.cell, frameRect: frame.rect.cgRect, style: project.style,
                                             photo: photo, framing: framing,
                                             hints: frame.cell.photoID.flatMap { hints[$0] }).textArea
    }

    /// 选中格子上第 index 个字块在成品上的位置（画布上的虚线框、拖字用）。
    func overlayPlacement(for frame: CollageLayout.Frame, index: Int = 0) -> CollageOverlays.Placement? {
        let all = overlayPlacements(for: frame)
        return all.indices.contains(index) ? all[index] : nil
    }

    /// 这一格全部字块的位置（和渲染器同一套算法、同一个先后：后面的让着前面的）。
    func overlayPlacements(for frame: CollageLayout.Frame) -> [CollageOverlays.Placement?] {
        guard !frame.cell.overlays.isEmpty, let page else { return [] }
        let map = photoMap
        let ids = page.photoIDs
        let photo = frame.cell.photoID.flatMap { map[$0] }
        let framing = CollageLayout.effectiveFraming(path: frame.path, cell: frame.cell, in: geometry.frames,
                                                     photos: map, tight: project.style.tightSmallCells)
        // 和渲染器一样：页级色调换进样式（底色取色、字的深浅按它），{frame} 按这一格的照片。
        let project = CollageLooks.project(self.editProject, page: page)
        let vars = CollageTypeset.cellVariables(
            CollageTypeset.variables(project: project, root: page.root, photos: map, pagePhotoIDs: ids, pageID: page.id),
            photo: photo)
        let bg = CollageRender.backgroundColor(project: project, pagePhotoIDs: ids, photos: map)
        return CollageRender.overlayPlacements(cell: frame.cell, frameRect: frame.rect.cgRect, project: project,
                                               photo: photo, framing: framing,
                                               hints: frame.cell.photoID.flatMap { hints[$0] }, vars: vars,
                                               background: bg)
    }

    /// 这一格照片上的字块展开占位符用的值（和 overlayPlacements、渲染器同一套：页级色调换进样式，{frame} 按这一格的
    /// 照片）：检视器字块按钮上的名字按展开后的字写（SHIGUANG、MARCH ISSUE，不是 masthead、[[month.）。
    func overlayVariables(at path: [Int]) -> [String: String] {
        guard let page else { return [:] }
        let map = photoMap
        let photo = page.root.node(at: path)?.cell?.photoID.flatMap { map[$0] }
        let project = CollageLooks.project(self.editProject, page: page)
        return CollageTypeset.cellVariables(
            CollageTypeset.variables(project: project, root: page.root, photos: map, pagePhotoIDs: page.photoIDs,
                                     pageID: page.id),
            photo: photo)
    }

    // MARK: - 场次

    /// 批量页换了场次：存当前的，读新场次的拼图项目。没打开文件夹时用一个默认项目文件，
    /// 那时做的拼图也不会丢。
    /// `batch`：批量页（托盘按它刷新判决、场、名次；成套从它拿全部照片）。不给 = 沿用上次给的。
    func attach(sessionDir: URL?, photoDir: URL?, batch: BatchStore? = nil) {
        if let batch { self.batch = batch }
        let newURL = sessionDir?.appendingPathComponent("collage.json")
            ?? stateDir.appendingPathComponent("scratch.json")
        guard newURL != projectURL else {
            // 同一个场次（切回拼图 tab）：批量页那边可能改过判决、调过场的间隔。
            // 照片文件夹可能挪过（同一个 key，书签跟到了新位置、重新定位过，审查 S04）：跟上，refreshFromBatch 才认这一场。
            self.photoDir = photoDir
            refreshFromBatch()
            return
        }
        finishCropEditForNavigation()
        // 换场次：暗房是给上一场开的，关掉（它手里的样张、预览都是上一场的照片）。
        closeDarkroom()
        flushProjectSave()
        projectURL = newURL
        // 主体蒙版跟着工程放（场次目录 / 拼图资料目录下的 collage_masks/）。
        CollageMasks.setDirectory(newURL.deletingLastPathComponent().appendingPathComponent("collage_masks"))
        self.photoDir = photoDir
        restoreExportFolder()
        sessionToken = UUID()
        // 上一场选的「当前跨页 / 自定义」不带到这一场（优化分析 A7）：跨页号对不上，按 ⌘E 以为导整本、实际只写一页。
        exportRange = .all
        estimatedSpineAsked = nil
        solveGeneration += 1
        isSolving = false
        pendingRefines.removeAll()
        refineEpoch += 1
        busyText = nil
        hintTask?.cancel()
        maskTask?.cancel()
        hints = [:]
        undoStack.removeAll()
        redoStack.removeAll()
        updateUndoFlags()
        // 换了工程：上一个工程里没收尾的拖动（手势被系统取消、没走到 endContinuousEdit）不再算「正在拖」
        continuousEditDepth = 0
        selection = nil
        selectedItem = nil
        clearAlternatives()
        albumDropped = []
        tray.reset()
        thumbsDeferred = false
        lookThumbKey = ""
        thumbs.looks = [:]
        styleThumbTask?.cancel()
        styleThumbKey = ""
        thumbs.styles = [:]
        templateThumbKeys = [:]
        templateThumbTask?.cancel()
        templateThumbsBusy = false
        thumbs.templates = [:]
        activeVariantID = nil
        variantThumbTask?.cancel()
        variantThumbKeys = [:]
        variantThumbTried = [:]
        thumbs.variants = [:]
        // 换了工程：关掉时记下的水印层 / 文字是上一个拼图的，不能恢复到这里；还在等照片的交接也不再套水印。
        stashedMarkLayers = [:]
        stashedMarkTexts = [:]
        watermarkRevision += 1
        var loaded = CollageProject()
        loaded.canvas = defaultCanvas
        loaded.style = defaultStyle
        projectSaveRefused = nil
        projectRefusedEdits = false
        projectLoadProblem = nil
        projectBackedUp = false
        projectWriteResult.reset()
        // 以前读不出、解不开都悄悄换成空工程，用户（或 AI）随便动一下，1 秒后就把整本相册和所有方案盖掉（审查 S02b）。
        // 解不开的先挪成 <工程>.corrupt-<时间>.json 保住原件；读不出来、挪不开的这次不存盘。没有这个文件是新场次的常态。
        let file = newURL.lastPathComponent
        switch SessionFiles.read(CollageProject.self, at: newURL) {
        case .missing:
            break
        case .ok(let decoded):
            // 源文件暂时找不到（移动硬盘没插）也保留在托盘里：格子会空着，插上盘就回来了。
            // 以前在这里直接删掉，下一次保存就把它们永久抹掉了。
            loaded = decoded
        case .corrupt(let moved?):
            lastError = "拼图工程 \(file) 解不开（被手改过或写坏了），原件已挪成 \(moved.lastPathComponent)，这里先从空的开始"
            projectLoadProblem = "\(file) 解不开，原件挪成了 \(moved.lastPathComponent)"
        case .corrupt(nil):
            projectSaveRefused = "拼图工程 \(file) 解不开、也挪不开：为免覆盖，这一场的拼图先不存盘（修好或移走它再打开这一场）"
            lastError = projectSaveRefused
            projectLoadProblem = "\(file) 解不开、也挪不开"
        case .unreadable(let why):
            projectSaveRefused = "拼图工程 \(file) 读不出来（\(why)）：为免覆盖，这一场的拼图先不存盘（重新打开这一场再读一次）"
            lastError = projectSaveRefused
            projectLoadProblem = "\(file) 读不出来（\(why)）"
        }
        project = loaded
        pageIndex = min(pageIndex, max(0, project.pages.count - 1))
        if project.pages.isEmpty { pageIndex = 0 }
        // 存盘时的快照会过时（之后重新判过、调过场的间隔）：按批量页现在的样子刷一遍。
        refreshFromBatch()
        computeHints(for: project.photos)
        setNeedsRender()
        schedulePageThumbs()
    }

    /// 托盘里批量页的照片按批量页现状刷新（判决、手动、场、场内名次、近似重复组、睁眼、EXIF、机身、帧号）。
    /// 只在批量页开着的就是这个工程的文件夹时做（换场次的通知先于 attach 到，别把上一场的同名照片刷进来）。
    /// 不进撤销；撤销栈里的旧工程一起刷 —— 撤销一步不会把旧判决带回来。
    func refreshFromBatch() {
        guard let batch, let photoDir, let batchDir = batch.photoDir,
              batchDir.standardizedFileURL.path == photoDir.standardizedFileURL.path,
              !project.photos.isEmpty || !project.variants.isEmpty else { return }
        let facts = CollageBridge.Facts(batch: batch)
        func refreshed(_ p: CollageProject) -> CollageProject? {
            var out = p
            var changed = false
            for i in out.photos.indices {
                guard let item = batch.item(withID: out.photos[i].id) else { continue }
                var ref = out.photos[i]
                CollageBridge.refresh(&ref, from: item, facts: facts)
                if ref != out.photos[i] {
                    out.photos[i] = ref
                    changed = true
                }
            }
            // 方案里存着自己那份照片（不在托盘里的也有）：只跟上文件路径（照片文件夹挪过，审查 S04）和换过原图的尺寸，
            // 别的照存时的样子。
            for v in out.variants.indices {
                for j in out.variants[v].project.photos.indices {
                    let ref = out.variants[v].project.photos[j]
                    guard let item = batch.item(withID: ref.id), ref.previewPath != nil else { continue }
                    var moved = ref
                    CollageBridge.followPaths(&moved, of: item)
                    if let size = facts.sizes[ref.id] {
                        moved.width = Int(size.width)
                        moved.height = Int(size.height)
                    }
                    if moved != ref {
                        out.variants[v].project.photos[j] = moved
                        changed = true
                    }
                }
            }
            return changed ? out : nil
        }
        guard let now = refreshed(project) else { return }
        undoStack = undoStack.map { refreshed($0) ?? $0 }
        redoStack = redoStack.map { refreshed($0) ?? $0 }
        project = now
        scheduleProjectSave()
        setNeedsRender()
        schedulePageThumbs()
    }

    /// 路人信息里顺手算的亮度、黑白抄进托盘的照片（编排、成套看 CollagePhotoRef 就够，不用再翻 hints）。
    /// 撤销栈里的一起抄：撤销回去的工程照样带着。
    private func adoptHintFacts() {
        func adopted(_ p: CollageProject) -> CollageProject? {
            var out = p
            var changed = false
            for i in out.photos.indices {
                guard let h = hints[out.photos[i].id] else { continue }
                if out.photos[i].meanLuma != h.meanLuma || out.photos[i].isMonochrome != h.isMonochrome {
                    out.photos[i].meanLuma = h.meanLuma
                    out.photos[i].isMonochrome = h.isMonochrome
                    changed = true
                }
            }
            return changed ? out : nil
        }
        guard let now = adopted(project) else { return }
        undoStack = undoStack.map { adopted($0) ?? $0 }
        redoStack = redoStack.map { adopted($0) ?? $0 }
        project = now
        scheduleProjectSave()
    }

    // MARK: - 托盘：导入

    /// 从批量页带照片进来（网格多选的「拼这几张」、精选、精华 Top N）。已在托盘里的不重复加。
    /// `layout` = 带进来之后直接排一版。
    func importFromBatch(ids: [String], batch: BatchStore, layout: Bool) {
        let items = ids.compactMap { batch.item(withID: $0) }
        addRefs(from: items, layout: layout ? .solve(ids) : .none, facts: CollageBridge.Facts(batch: batch))
    }

    func importVerdicts(batch: BatchStore, includeUsable: Bool) {
        let items = batch.items.filter { $0.verdict == .pick || (includeUsable && $0.verdict == .usable) }
        addRefs(from: items, layout: .none, facts: CollageBridge.Facts(batch: batch))
    }

    /// 「带照片 › 客户选中 (N)」：批量页导入的客户选择（不看判决：客户选中的废片也带进来，编排时照样上）。
    func importClientPicks(batch: BatchStore) {
        let items = batch.items.filter { batch.clientPicks.contains($0.id) }
        addRefs(from: items, layout: .none, facts: CollageBridge.Facts(batch: batch))
    }

    func importTop(_ n: Int, batch: BatchStore) {
        let ids = batch.topPicks(n).ids
        addRefs(from: ids.compactMap { batch.item(withID: $0) }, layout: .none, facts: CollageBridge.Facts(batch: batch))
    }

    /// 水印页「拼图 (N) →」带过来的原图：认得出是批量页的照片按批量 id 进（带人脸、分数），认不出的按
    /// 文件进 —— 两种合起来只排一次版（分开导入会起两次求解，后回来的把先排的盖掉）。`order`：带过来的
    /// 顺序（批量 id 和 CollageBridge.fileID 穿插着）。张数有上限（handoffSingleLimit / handoffSpreadLimit）。
    /// `then(true)`：读完、排版发起之后再做（交接时套水印放这里，它的提示不会被「托盘加入 N 张」盖掉）；
    /// 一张都没带进来（都读不了、本来就没有）= `then(false)`（交接把占的号还回去）。进托盘、排版、then 里的
    /// 改动合成**一步撤销**：撤销一次回到交接之前。
    func importMixed(items: [BatchItem], files: [URL], order: [String], then: @escaping (Bool) -> Void) {
        addRefs(from: items, files: files, layout: .handoff(order, then: then))
    }

    private enum AfterImport {
        case none
        case solve([String])
        /// 水印页交接：排版有张数上限；进托盘 + 排版 + then 算一步撤销。
        case handoff([String], then: (Bool) -> Void)
    }

    /// `files`：外部文件（id 见 CollageBridge.fileID）。`facts`：场内名次、手动判的（不给 = 按 attach 时的批量页）。
    private func addRefs(from items: [BatchItem], files: [URL] = [], layout: AfterImport,
                         facts given: CollageBridge.Facts? = nil) {
        let facts = given ?? batch.map { CollageBridge.Facts(batch: $0) } ?? CollageBridge.Facts()
        guard !items.isEmpty || !files.isEmpty else {
            setNotice("没有可带进来的照片")
            if case .handoff(_, let then) = layout { then(false) }
            return
        }
        if items.isEmpty {
            busyText = "分析 \(files.count) 张照片的人脸…"
        } else {
            busyText = "读取 \(items.count + files.count) 张照片…"
        }
        let token = sessionToken
        // 带进来之后要排版的：读照片期间套了模板、撤销，读完就只进托盘、不再排（不能盖掉刚做的）。
        var ticket: SolveTicket?
        switch layout {
        case .none: break
        case .solve, .handoff: ticket = beginSolve()
        }
        // 交接张数超过单张拼图的上限：挑最好的几张排。挑片第一次要算特征（可能好几秒），和读照片一起放后台。
        var pickLimit: Int?
        if case .handoff(let ids, _) = layout, !isAlbum, Self.unique(ids).count > Self.handoffSingleLimit {
            pickLimit = Self.handoffSingleLimit
        }
        let limit = pickLimit
        Task { [weak self] in
            let (refs, picked) = await Task.detached(priority: .userInitiated) { () -> ([CollagePhotoRef], [String]?) in
                let refs = items.compactMap { CollageBridge.ref(from: $0, facts: facts) }
                    + files.compactMap(CollageBridge.ref(fromFile:))
                return (refs, limit.map { CollageSelect.pick($0, from: refs).map(\.id) })
            }.value
            guard let self, self.sessionToken == token else { return }
            self.busyText = nil
            switch layout {
            case .none:
                self.mergeIntoTray(refs)
            case .solve(let ids):
                self.mergeIntoTray(refs)
                if let ticket, ticket.generation == self.solveGeneration {
                    self.isSolving = false
                    self.layoutRequested(ids.filter { id in refs.contains { $0.id == id } })
                }
            case .handoff(let ids, let then):
                self.landHandoff(refs, order: ids, picked: picked, ticket: ticket, then: then)
            }
        }
    }

    // MARK: - 水印页交接

    /// 水印页「拼图 (N) →」一次最多排几张：单张拼图 9 张（再多格子太小，每张上的水印都看不清），相册一个
    /// 跨页 6 张。多的只进托盘。
    static let handoffSingleLimit = 9
    static let handoffSpreadLimit = 6

    /// 交接的照片读完了：进托盘、排版、then（套水印）合成一步撤销。排版是后台算完才落下来的，发起时就说好
    /// 不另记撤销（recordUndo: false），落下来也并进这一步。
    private func landHandoff(_ refs: [CollagePhotoRef], order: [String], picked: [String]?, ticket: SolveTicket?,
                             then: (Bool) -> Void) {
        let current = ticket.map { $0.generation == solveGeneration } ?? false
        if current { isSolving = false }
        guard !refs.isEmpty else {
            setNotice("带过来的照片都读不了")
            then(false)
            return
        }
        let loaded = Self.unique(order).filter { id in refs.contains { $0.id == id } }
        asOneUndoStep {
            mergeIntoTray(refs)
            // 读照片期间套了模板、撤销、又排了一版：只进托盘，不再排（同批量页）。
            if current { layoutHandoff(loaded, picked: picked) }
            then(true)
        }
    }

    /// 交接的排版。单张拼图超过上限：只排挑出来的那几张，其余留在托盘里。相册：新开一个跨页放；一个跨页
    /// 放不下就只进托盘 —— 不替用户点「自动编排」：它按托盘里全部照片把整本重排，已经排好的跨页都会换掉。
    private func layoutHandoff(_ ids: [String], picked: [String]?) {
        if isAlbum {
            let used = usedPhotoIDs
            let fresh = ids.filter { !used.contains($0) }
            guard fresh.count > Self.handoffSpreadLimit else {
                layoutRequested(ids, recordUndo: false)
                return
            }
            let hint = used.isEmpty ? "点「自动编排」排成相册" : "拖进跨页，或点「自动编排」用托盘里全部照片重排整本"
            setNotice("\(fresh.count) 张已放进托盘（一个跨页最多放 \(Self.handoffSpreadLimit) 张）：" + hint)
            return
        }
        guard ids.count > Self.handoffSingleLimit else {
            layoutRequested(ids, recordUndo: false)
            return
        }
        // 读照片时还是相册、读完切回了单张：没挑过，按带过来的顺序取前几张。
        let chosen = picked ?? Array(ids.prefix(Self.handoffSingleLimit))
        layoutRequested(chosen, recordUndo: false)
        setNotice("托盘放了 \(ids.count) 张，先排了挑出来的 \(chosen.count) 张，其余在托盘里")
    }

    /// 批量页「拼图 (N)」带进来的这几张：单张拼图按开关上的网格 / 散落排（以前一律排成网格）；相册在
    /// 当前跨页后面新开跨页放它们（以前直接把当前跨页换掉 —— 那一页原来的照片从书里没了，已经在
    /// 别的跨页上的照片还会出现两次），已经在相册里的不重复放。
    /// 相册（F3）：按拍摄先后切成几个新跨页，每跨页最多照默认编排（CollageAlbum.handoffCap：目标跨页数的每跨页最多、
    /// 没设是 5 张；婚礼相册 3 张，不套 fine-art 的版式规则）—— 以前没上过版的全塞进一个跨页，40 张就是 40 格。
    /// 新跨页当场按 PageSolve.quickTries 搜一小会儿排好、插上，再说「放了 N 张」（提示出来的时候照片已经在上面了）；
    /// 之后在后台精排（refinePages），不另记撤销。以前是先插空跨页、整个放到后台排，被用户接着的一下（往第一个新跨页
    /// 拖一张、打个字）作废就一直空着，提示却早说放好了（审查 R1#2）。
    /// `recordUndo = false`：跟着别的操作一起（交接），排版落下来不另记撤销。
    private func layoutRequested(_ ids: [String], recordUndo: Bool = true) {
        guard !ids.isEmpty else { return }
        guard isAlbum else {
            layoutFresh(photoIDs: ids, recordUndo: recordUndo)
            return
        }
        let used = usedPhotoIDs
        let fresh = Self.unique(ids).filter { !used.contains($0) }
        guard !fresh.isEmpty else {
            setNotice("这几张已经都在相册的跨页里了")
            return
        }
        let map = photoMap
        let groups = CollageAlbum.handoffChunks(fresh.compactMap { map[$0] },
                                                cap: CollageAlbum.handoffCap(theme: project.albumTheme,
                                                                             budget: project.albumBudget))
        guard !groups.isEmpty else { return }
        // 以前后台排版发起时（beginSolve）顺带作废了还在算的那次（这一页的「换一批」）；现在不发起后台求解，照旧作废 ——
        // 马上要翻到新跨页，它回来也落不下，按钮却一直灰着。
        cancelSolveIfRunning()
        // 种子同以前（solvePages）：这一次加一，第几个新跨页再加几。同步这一步和精排用同一个种子。
        let ctx = spreadContext
        solveSeed &+= 1
        let seed = solveSeed
        let fallback = CollageLayout.blankRoot(for: project.canvas)
        let jobs = groups.map { PageSolve(photos: $0, fallback: fallback) }
        let seeds = jobs.indices.map { seed &+ UInt64($0) }
        let pages = zip(jobs, seeds).map { CollagePage(root: $0.landing(ctx, seed: $1)) }
        if recordUndo { pushUndo() }
        let at = min(project.pages.count, pageIndex + 1)
        project.pages.insert(contentsOf: pages, at: at)
        pageIndex = at
        clearAlternatives()
        commitEdit()
        let range = groups.count == 1 ? "第 \(at + 1) 个跨页" : "第 \(at + 1)–\(at + groups.count) 个跨页"
        setNotice("在\(range)放了 \(fresh.count) 张" + (fresh.count < ids.count ? "（其余已经在相册里）" : ""))
        // 新跨页和排版算同一步撤销：精排落下来不另记（交接时这一步是外面那一组的）。
        refinePages(zip(pages, zip(jobs, seeds)).map { RefineJob(pageID: $0.id, job: $1.0, seed: $1.1, landed: $0.root) },
                    context: ctx)
    }

    /// `layout`：读完直接排一版（同批量页「拼图 (N)」）。
    func addFiles(_ urls: [URL], layout: Bool = false) {
        var files: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let contents = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                                              options: [.skipsHiddenFiles])) ?? []
                files += contents.filter { ImageLoader.imageExtensions.contains($0.pathExtension.lowercased()) }
                    .sorted { $0.path < $1.path }
            } else if ImageLoader.imageExtensions.contains(url.pathExtension.lowercased()) {
                files.append(url)
            }
        }
        guard !files.isEmpty else {
            setNotice("没有可导入的照片（格式不支持）")
            return
        }
        // 同一张的 RAW 和 JPG（RAW+JPG 双存的文件夹、托盘里已经有这一张的 JPG）只收 JPG（CollageHandoff.pairedExternalFiles）。
        let paired = CollageHandoff.pairedExternalFiles(files, trayPaths: project.photos.map(\.path))
        guard !paired.kept.isEmpty else {
            setNotice("这 \(paired.skippedRaw) 张 RAW 的同名 JPG 已经在托盘里了（RAW+JPG 只留 JPG）")
            return
        }
        files = paired.kept
        addRefs(from: [], files: files, layout: layout ? .solve(files.map(CollageBridge.fileID)) : .none)
    }

    private func mergeIntoTray(_ refs: [CollagePhotoRef]) {
        let existing = Set(project.photos.map(\.id))
        let fresh = refs.filter { !existing.contains($0.id) }
        guard !fresh.isEmpty else {
            if !refs.isEmpty { setNotice("这些照片已经在托盘里了") }
            return
        }
        pushUndo()
        project.photos.append(contentsOf: fresh)
        scheduleProjectSave()
        computeHints(for: fresh)
        setNotice("托盘加入 \(fresh.count) 张")
    }

    /// 从托盘拿掉一张；用到它的格子变成空格（占位）。
    func removeFromTray(_ id: String) {
        removeFromTray([id])
    }

    /// 从托盘拿掉几张（托盘多选、「移除没用上的」……），一步撤销；用到它们的格子变成空格（占位），
    /// 不拦也不弹框（同 iPhoto：连格子一起清，靠 ⌘Z 兜底）。拿掉不止一张、或者有上了版的，状态栏说一句。
    func removeFromTray(_ ids: [String]) {
        let gone = Set(ids).intersection(project.photos.map(\.id))
        guard !gone.isEmpty else { return }
        let placed = gone.filter { photoUsage[$0] != nil }.count
        cancelSolveIfRunning()
        pushUndo()
        project.photos.removeAll { gone.contains($0.id) }
        pruneMarkSkips()
        for i in project.pages.indices {
            var root = project.pages[i].root
            for path in root.leafPaths() where root.node(at: path)?.cell?.photoID.map(gone.contains) == true {
                root.update(at: path) { $0.cell?.photoID = nil; $0.cell?.crop = nil }
            }
            project.pages[i].root = root
            project.pages[i].contactSheet?.frames.removeAll { gone.contains($0) }
            project.pages[i].items.removeAll { $0.kind == .photo && $0.photoID.map(gone.contains) == true }
            // 贴在那张相纸上的胶带一起拿掉（以前留在原地悬空）。
            project.pages[i].items = CollageItems.pinAll(project.pages[i].items, canvas: project.canvas)
        }
        project.bookCover?.clearPhotos(gone)
        tray.prune(to: Set(project.photos.map(\.id)))
        commitEdit()
        if gone.count > 1 || placed > 0 {
            setNotice("从托盘移除 \(gone.count) 张" + (placed > 0 ? "（其中 \(placed) 张原来在版式里，留了空格）" : "")
                      + " · ⌘Z 撤销")
        }
    }

    /// 托盘里没上任何一页的照片（「移除没用上的」）。
    var unusedTrayIDs: [String] {
        let usage = photoUsage
        // 只上了封面的也算用上了（不然「移除没用上的」会把封面那张拿掉）。
        let cover = Set(project.bookCover?.photoIDs ?? [])
        return project.photos.filter { usage[$0.id] == nil && !cover.contains($0.id) }.map(\.id)
    }

    /// 相册去重（fine-art：编排）拿掉、现在也还没上任何一页的照片（「移除相似拿掉的」）。
    var droppedTrayIDs: [String] {
        let usage = photoUsage
        let cover = Set(project.bookCover?.photoIDs ?? [])
        return project.photos.filter { albumDroppedIDs.contains($0.id) && usage[$0.id] == nil && !cover.contains($0.id) }
            .map(\.id)
    }

    /// 清空托盘和版式：照片、跨页、相册封面一起拿掉（一步撤销）。封面也去掉：跨页都没了，留着一张照片全空的封面只会在
    /// 导出前检查里报空格（以前封面的格子还指着托盘里已经没有的照片，渲染缺图、检查又查不出来，R1#8）。
    func clearTray() {
        cancelPendingSolve()
        pushUndo()
        project.photos.removeAll()
        project.pages.removeAll()
        project.bookCover = nil
        pruneMarkSkips()
        pageIndex = 0
        clearAlternatives()
        albumDropped = []
        tray.reset()
        commitEdit()
    }

    /// 「这张不加」只记托盘里的照片：拿出托盘就忘掉（以后再带进来照常加水印，摘要也不再数它）。
    /// 直接改工程，和拿掉照片是同一步撤销。
    private func pruneMarkSkips() {
        guard let skips = project.watermark?.skipPhotoIDs, !skips.isEmpty else { return }
        let inTray = Set(project.photos.map(\.id))
        let kept = skips.filter { inTray.contains($0) }
        if kept.count != skips.count { project.watermark?.skipPhotoIDs = kept }
    }

    private func computeHints(for photos: [CollagePhotoRef]) {
        let todo = photos.filter { hints[$0.id] == nil }
        // 已经算过路人信息的（这一场早先进过托盘、拿出去又带回来）：亮度、黑白直接抄进新的托盘照片。以前只在一批
        // 算完时抄，都算过就不抄，再带进来的照片「黑白」「亮度」是空的，自动编排的整章黑白就没了。
        if todo.count < photos.count { adoptHintFacts() }
        guard !todo.isEmpty else { return }
        let previous = hintTask
        let token = sessionToken
        hintRunsPending += 1
        hintTask = Task { [weak self] in
            // 换了场次、作废了也算跑完（早退走这里）；正常跑完在抄完事实、+1 版本号之后才减。
            defer { self?.hintRunsPending -= 1 }
            await previous?.value
            for p in todo {
                if Task.isCancelled { return }
                // 画面特征（相册去重、换照片的「相似」用）顺手先算好（F7 / 审查 P06b：一张十几毫秒，以前编排时才现算，
                // 去重只敢比分数前 120 张）。废片不算（编排不要它们，客户选中的除外）。
                let print = p.verdict != .reject || p.clientPick
                let h = await Task.detached(priority: .utility) { () -> CollageCrop.Hints in
                    let h = CollageVision.hints(for: p)
                    if print { _ = CollageVision.featurePrint(p) }
                    return h
                }.value
                guard let self, self.sessionToken == token else { return }
                self.hints[p.id] = h
            }
            self?.adoptHintFacts()
            self?.hintsVersion += 1
            self?.setNeedsRender()
            // 蒙版预热另起一个任务（在这一批减一之前排上，命令行等的计数不会中间断一下）。
            self?.prewarmMasks(todo, token: token)
        }
    }

    /// 主体蒙版预热：这一页的先算，其余按分数从高到低（多半是主图）。渲染用到时自己同步拿，这里只是先填好内存和
    /// 磁盘缓存；头顶、覆盖率抄进 Hints 给挑主图这类便宜的用处看。一批接一批（Vision 只有一个在算），不放在路人信息
    /// 的任务里：新加进托盘的照片不用等上一批蒙版（几十张 × 15–20 ms）算完才开始算路人。
    private func prewarmMasks(_ photos: [CollagePhotoRef], token: UUID) {
        let previous = maskTask
        maskRunsPending += 1
        maskTask = Task { [weak self] in
            defer { self?.maskRunsPending -= 1 }
            await previous?.value
            guard let order = self?.maskOrder(photos) else { return }
            for p in order {
                if Task.isCancelled { return }
                let m = await Task.detached(priority: .utility) { CollageMasks.mask(for: p) }.value
                guard let self, self.sessionToken == token else { return }
                if let m, var h = self.hints[p.id] {
                    h.headTop = m.headTop
                    h.maskCoverage = m.coverage
                    self.hints[p.id] = h
                }
            }
            self?.masksVersion += 1
            self?.setNeedsRender()
        }
    }

    /// 蒙版预热的先后：当前页上的照片先，其余按分数从高到低。
    private func maskOrder(_ photos: [CollagePhotoRef]) -> [CollagePhotoRef] {
        let onPage = Set(page?.photoIDs ?? [])
        return photos.sorted { a, b in
            let pa = onPage.contains(a.id)
            let pb = onPage.contains(b.id)
            if pa != pb { return pa }
            if a.score != b.score { return a.score > b.score }
            return a.id < b.id
        }
    }

    // MARK: - 排版

    /// 自动挑 n 张（分数 + 多样性）排一版；n 为空 = 托盘里全部（最多 12 张）。
    func autoLayout(count: Int?) {
        let pool = project.photos
        guard !pool.isEmpty else {
            setNotice("托盘是空的：先从批量页带照片进来")
            return
        }
        let n = min(count ?? min(pool.count, 12), pool.count)
        // 按开关上显示的排（撤销回网格之后开关显示网格，偏好可能还是散落）。
        let style = effectiveLayoutStyle
        busyText = "挑片中…"
        // 挑片也在作废机制里：挑片期间（第一次要算特征，可能好几秒）套了模板、撤销、换了模式，
        // 挑完不能再把它们盖掉。
        let ticket = beginSolve()
        Task { [weak self] in
            let chosen = await Task.detached(priority: .userInitiated) { CollageSelect.pick(n, from: pool) }.value
            guard let self, self.sessionToken == ticket.session else { return }
            if self.busyText == "挑片中…" { self.busyText = nil }
            guard ticket.generation == self.solveGeneration else { return }
            self.isSolving = false
            if style == .scatter, !self.isAlbum {
                self.scatter(photoIDs: chosen.map(\.id), spec: self.page?.scatter ?? CollageScatterSpec())
            } else {
                self.solve(photoIDs: chosen.map(\.id))
            }
        }
    }

    /// 开关上显示的：有版就看这一页是不是散落版（撤销、换场次之后也对得上），没版看偏好。
    var effectiveLayoutStyle: LayoutStyle {
        guard let page else { return layoutStyle }
        return page.freeform ? .scatter : .grid
    }

    /// 空画布上第一次排版（拖进第一张照片）：按开关上的网格 / 散落。
    func layoutFresh(photoIDs: [String], recordUndo: Bool = true) {
        if effectiveLayoutStyle == .scatter, !isAlbum {
            scatter(photoIDs: photoIDs, spec: page?.scatter ?? CollageScatterSpec(), recordUndo: recordUndo)
        } else {
            solve(photoIDs: photoIDs, recordUndo: recordUndo)
        }
    }

    /// 网格 ↔ 散落：同一组照片换一种排法（已经有版的话立刻重排）。网格的文字格、压字记在散落页上，
    /// 文字格变成同位置的手写字；切回网格时照着恢复。
    func setLayoutStyle(_ style: LayoutStyle) {
        if style != layoutStyle {
            layoutStyle = style
            scheduleStateSave()
        }
        // 相册的跨页由编排决定，这个开关只管单张拼图。
        guard !isAlbum, let page else { return }
        let toScatter = style == .scatter
        guard toScatter != page.freeform else { return }
        cancelPendingSolve()
        guard !page.photoIDs.isEmpty else {
            // 页上只有贴纸、手写字：不用重排，直接换页面类型（以前什么都不做，开关又弹回去）。
            pushUndo()
            var p = page
            p.freeform = toScatter
            if toScatter {
                p.scatter = p.scatter ?? CollageScatterSpec()
                p.items = itemsKeptForScatter(from: page)
                // 帧全拿掉了的印样：离开印样（不然一页又是散落又是印样，渲染走印样、拖进来的却放成相纸）；
                // 印样的切分树是个空叶子，没有网格可记。
                p.gridRoot = page.contactSheet == nil ? page.root : nil
                p.contactSheet = nil
                p.root = .leaf(CollageCell())
            } else if let grid = restoredGrid(from: page) {
                p.items = decorationsForGrid(from: page, consumed: consumedSourceItems(page))
                p.root = grid
                p.gridRoot = nil
            } else {
                // 记着的网格对不上了（照片全删了）：文字格回不去，那些字留成手写字。
                p.items = decorationsForGrid(from: page, consumed: [])
                p.root = CollageLayout.blankRoot(for: project.canvas)
                p.gridRoot = nil
            }
            setPage(p)
            commitEdit()
            return
        }
        if toScatter {
            scatter(photoIDs: page.photoIDs, spec: page.scatter ?? CollageScatterSpec())
        } else if let grid = restoredGrid(from: page) {
            // 照片没变：原样还原切过来之前的网格（重新求解会把顶上的标题横幅排成角落里的小格）。
            pushUndo()
            let decorations = decorationsForGrid(from: page, consumed: consumedSourceItems(page))
            var p = CollagePage(root: grid, items: decorations, freeform: false, scatter: page.scatter)
            p.id = page.id
            setPage(p)
            clearAlternatives()
            commitEdit()
        } else {
            solve(photoIDs: page.photoIDs)
        }
    }

    /// 散落切回网格、这页的照片还是那几张：还原切过来之前的网格 —— 手写字改过的写回对应文字格，
    /// 删掉了的文字格去掉。照片有增减就返回 nil（重新求解）。
    private func restoredGrid(from page: CollagePage) -> CollageNode? {
        guard page.freeform, var grid = page.gridRoot, Set(grid.photoIDs) == Set(page.photoIDs) else { return nil }
        var converted: [Int: CollageItem] = [:]
        for it in page.items {
            if let i = it.sourceCell, converted[i] == nil { converted[i] = it }
        }
        let textPaths = grid.leafPaths().filter { grid.node(at: $0)?.cell?.kind == .text }
        var removed: [Int] = []
        for (index, path) in textPaths.enumerated() {
            if let t = converted[index]?.text {
                grid.update(at: path) { $0.cell?.text = t }
            } else {
                removed.append(index)
            }
        }
        // 删文字格不改变剩下叶子的阅读顺序：按序号从小到大删，每删一个后面的序号减一。
        for (k, index) in removed.enumerated() {
            let paths = grid.leafPaths().filter { grid.node(at: $0)?.cell?.kind == .text }
            guard !grid.isLeaf, paths.indices.contains(index - k) else { break }
            grid = CollageLayout.remove(at: paths[index - k], from: grid)
        }
        return grid
    }

    /// 托盘菜单「只用这张 / 加进当前版」：按这一页现在的排法重排（散落版不能被换成网格）。
    /// 相册里已经排在别的跨页上的不放（F5），其余照排；剩下的和这一页现在的一样就不动。
    func relayout(photoIDs: [String]) {
        var ids = photoIDs
        // 编辑封面时不管 F5：封面常用书里的一张（placeOnCover 同样允许跨页上已有的照片，两边一致）。
        if isAlbum, !editingCover {
            let elsewhere = Set(usedOnOtherSpreads(ids))
            if !elsewhere.isEmpty {
                _ = refuseOtherSpreads(ids)
                ids = ids.filter { !elsewhere.contains($0) }
                guard !ids.isEmpty, Set(ids) != Set(page?.photoIDs ?? []) else { return }
            }
        }
        if isFreeform {
            scatter(photoIDs: ids, spec: page?.scatter ?? CollageScatterSpec())
        } else {
            solve(photoIDs: ids)
        }
    }

    /// 散落版：同一组照片撒一批备选，当前页换成最好的那版。页上留下来的横排标题占着的上下一截让开。
    /// `recordUndo = false`：跟着别的操作一起的（切相册时重撒），和那个操作算同一步撤销。
    func scatter(photoIDs: [String], spec: CollageScatterSpec, recordUndo: Bool = true) {
        let map = photoMap
        let photos = Self.unique(photoIDs).compactMap { map[$0] }
        guard !photos.isEmpty else { return }
        solveSeed &+= 1
        let ctx = context
        let seed = solveSeed
        let kept = page.map { itemsKeptForScatter(from: $0) } ?? []
        let reserve = CollageScatter.reserveBands(for: kept, canvas: project.canvas)
        let ticket = beginSolve(recordUndo: recordUndo)
        Task { [weak self] in
            let results = await Task.detached(priority: .userInitiated) {
                CollageScatter.generate(photos: photos, spec: spec, context: ctx, seed: seed, keep: 12, reserve: reserve)
            }.value
            self?.finishSolve(ticket, results, scatter: spec)
        }
    }

    /// 散落重撒时这一页留下来的图层：手写字、手动加的贴纸（自动撒的相纸和胶带换新的；相纸按这一页
    /// 的照片重新撒）。从网格切过来的：网格上的贴纸、手写字，再加上文字格转成的手写字。
    private func itemsKeptForScatter(from page: CollagePage) -> [CollageItem] {
        let loose = page.items.filter { $0.kind != .photo && !$0.generated }
        if page.freeform { return loose }
        // 网格上的胶带、回形针是贴在格子边上的：照片撒开以后它们没有着落，不带过去。
        let keep = loose.filter { !($0.kind == .sticker && ($0.sticker.isTape || $0.sticker == .clip)) }
        return keep + textItems(fromGrid: page.root)
    }

    /// 散落切回网格时，哪些「文字格转来的字」会变回文字格：记着的网格里有这一格、每一格认第一个
    /// （和 textCellsForGrid、restoredGrid 同一个规则）。其余的（复制出来的、网格已经没了的）留成手写字。
    private func consumedSourceItems(_ page: CollagePage) -> Set<UUID> {
        guard let grid = page.gridRoot else { return [] }
        let textCount = grid.leaves.filter { $0.kind == .text }.count
        var seen = Set<Int>()
        var out = Set<UUID>()
        for it in page.items {
            if let i = it.sourceCell, i < textCount, seen.insert(i).inserted { out.insert(it.id) }
        }
        return out
    }

    /// 散落 → 网格带过去的装饰：自动撒的相纸和胶带不要、贴在相纸上的不要（相纸变成格子了），
    /// 变回文字格的字不要；其余手写字、贴纸留着（不再是文字格转来的）。
    private func decorationsForGrid(from page: CollagePage, consumed: Set<UUID>) -> [CollageItem] {
        page.items
            .filter { $0.kind != .photo && !$0.generated && $0.attach == nil && !consumed.contains($0.id) }
            .map { item -> CollageItem in
                var out = item
                out.sourceCell = nil
                return out
            }
    }

    /// 网格的文字格变成同位置、同大小的手写字图层（散落版不画格子，标题不能凭空没了）。
    private func textItems(fromGrid root: CollageNode) -> [CollageItem] {
        let canvas = project.canvas
        let frames = CollageLayout.pageGeometry(root, canvas: canvas, style: project.style).frames
        let textPaths = root.leafPaths().filter { root.node(at: $0)?.cell?.kind == .text }
        var out: [CollageItem] = []
        for (index, path) in textPaths.enumerated() {
            guard let frame = frames.first(where: { $0.path == path }), let text = frame.cell.text else { continue }
            let r = frame.rect.cgRect
            var item = CollageItem(kind: .text)
            item.text = text
            item.sourceCell = index
            item.cx = Double(r.midX) / Double(max(1, canvas.width))
            item.cy = Double(r.midY) / Double(max(1, canvas.height))
            item.width = Double(r.width) / canvas.shortSide
            item.height = Double(r.height) / canvas.shortSide
            item.rotation = 0
            out.append(item)
        }
        return out
    }

    /// 重排网格时要带上的文字格：网格页就是它自己的文字格；散落页是切过来之前记着的那些 ——
    /// 内容按散落版上对应的手写字（可能改过），那行手写字删掉了的文字格也不要。
    private func textCellsForGrid(from page: CollagePage) -> [CollageCell] {
        guard page.freeform else { return page.root.leaves.filter { $0.kind == .text } }
        guard let grid = page.gridRoot else { return [] }
        var converted: [Int: CollageItem] = [:]
        for it in page.items {
            if let i = it.sourceCell, converted[i] == nil { converted[i] = it }
        }
        var out: [CollageCell] = []
        for (index, cell) in grid.leaves.filter({ $0.kind == .text }).enumerated() {
            guard let item = converted[index] else { continue }
            var c = cell
            if let t = item.text { c.text = t }
            out.append(c)
        }
        return out
    }

    /// 去重、保序：同一张照片复制过一份，重排时只排一次。
    nonisolated static func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// 用这些照片（按给定顺序）求解一批备选，当前页换成最好的那版。这一页的文字格（散落页记着的
    /// 网格文字格）一起排进去 —— 以前托盘菜单「加进当前版」、切回网格都会把标题格丢掉。
    func solve(photoIDs: [String], recordUndo: Bool = true) {
        let map = photoMap
        let photos = Self.unique(photoIDs).compactMap { map[$0] }
        guard !photos.isEmpty else { return }
        solveSeed &+= 1
        let texts = page.map { textCellsForGrid(from: $0) } ?? []
        runSolve(photos: photos, texts: texts, seed: solveSeed, recordUndo: recordUndo)
    }

    /// 换一批：同一组照片、新的随机种子；有锁定的格子就只重排没锁的区域。最优解常常还是现在这个
    /// 结构（只换了照片位置，看起来等于没换）—— 落版时避开这一页最近出过的几种形状。
    func regenerate() {
        guard let root, let page else { return }
        if isAlbum, project.albumTheme == .fineArt {
            // fine-art 跨页是编排按版心算的（完整显示、卡纸留白、不跨缝），求解器的满铺网格会把它拆掉。
            setNotice("婚礼相册的跨页按编排出版式，没有「换一批」：想重排点「自动编排」，或把编排换回「默认」")
            return
        }
        if page.contactSheet != nil {
            // 印样的版式由帧和规格定（一卷就是一卷），没有「换一版」。
            setNotice("印样按拍摄先后排，没有备选：改规格、每条帧数在右栏「格式 › 印样」里（点画布空白处）")
            return
        }
        if page.freeform {
            scatter(photoIDs: page.photoIDs, spec: page.scatter ?? CollageScatterSpec())
            return
        }
        solveSeed &+= 1
        let avoid = noteShape(root)
        let hasLocks = root.leaves.contains { $0.locked }
        if hasLocks {
            let ctx = context
            let seed = solveSeed
            let ticket = beginSolve()
            Task { [weak self] in
                let results = await Task.detached(priority: .userInitiated) {
                    CollageLayout.solveKeepingLocks(current: root, context: ctx, tries: 6000, keep: 16, seed: seed)
                }.value
                self?.finishSolve(ticket, results, avoiding: avoid)
            }
        } else {
            let map = photoMap
            let photos = Self.unique(root.photoIDs).compactMap { map[$0] }
            let texts = root.leaves.filter { $0.kind == .text }
            runSolve(photos: photos, texts: texts, seed: solveSeed, avoiding: avoid)
        }
    }

    /// 换一批最近出过的形状（按页记；换了页重记）：连按几次不在同两版之间来回跳。
    private var recentShapes: (pageID: UUID?, classes: [String]) = (nil, [])

    private func noteShape(_ root: CollageNode) -> [String] {
        let id = page?.id
        if recentShapes.pageID != id { recentShapes = (id, []) }
        let shape = root.shapeClass
        recentShapes.classes.removeAll { $0 == shape }
        recentShapes.classes.append(shape)
        if recentShapes.classes.count > 3 { recentShapes.classes.removeFirst() }
        return recentShapes.classes
    }

    private func runSolve(photos: [CollagePhotoRef], texts: [CollageCell], seed: UInt64, avoiding: [String] = [],
                          recordUndo: Bool = true) {
        let ctx = context
        let ticket = beginSolve(recordUndo: recordUndo)
        Task { [weak self] in
            let results = await Task.detached(priority: .userInitiated) {
                CollageLayout.solve(CollageLayout.Request(photos: photos, textCells: texts, context: ctx,
                                                          tries: 16000, keep: 18, seed: seed))
            }.value
            self?.finishSolve(ticket, results, avoiding: avoiding)
        }
    }

    /// 发起求解时记下：第几次、哪个场次、哪一页。回来时任何一样变了就丢弃 ——
    /// 算到一半点了别的跨页，结果不能盖到那一页上；换了场次更不能写进新场次的文件。
    private struct SolveTicket {
        let generation: Int
        let session: UUID
        let pageID: UUID?
        /// false = 结果落下来不另记撤销（和发起它的操作算同一步）。
        var recordUndo = true
        /// 发起时撤销栈记过几步（undoPushes）。
        var pushes = 0
    }

    /// 用户做了会整页换掉的操作（套模板、撤销、切网格/散落、换模式）：还在算的那次求解作废，
    /// 不能等它回来把用户刚做的覆盖掉。
    private func cancelPendingSolve() {
        solveGeneration += 1
        isSolving = false
    }

    /// 编辑这一页（挪格子、加贴纸、拖字、换画布……）：还在算的「换一批」作废 —— 后做的动作说了算，
    /// 算完回来不能把刚做的编辑盖掉（相册里还会让同一张照片出现在两个跨页上）。没在算就什么都不动
    /// （备选缩略图按代号认领，不能无故作废）。
    private func cancelSolveIfRunning() {
        guard isSolving else { return }
        cancelPendingSolve()
    }

    private func beginSolve(recordUndo: Bool = true) -> SolveTicket {
        solveGeneration += 1
        isSolving = true
        return SolveTicket(generation: solveGeneration, session: sessionToken, pageID: page?.id, recordUndo: recordUndo,
                           pushes: undoPushes)
    }

    private func finishSolve(_ ticket: SolveTicket, _ results: [CollageLayout.Scored],
                             scatter: CollageScatterSpec? = nil, avoiding: [String] = []) {
        guard ticket.generation == solveGeneration else { return }   // 更新的一次还在算
        isSolving = false
        guard ticket.session == sessionToken, ticket.pageID == page?.id else { return }
        let ordered = avoiding.isEmpty ? results : CollageLayout.preferringNewShape(results, avoiding: avoiding)
        adopt(ordered, scatter: scatter, recordUndo: ticket.recordUndo)
        if !ticket.recordUndo, !ordered.isEmpty { carryIntoLaterSteps(since: ticket.pushes) }
    }

    /// 不另记撤销的求解（交接、切相册重撒）算在发起它的那一步里；算的时候用户又做了不作废求解的改动（改水印、
    /// 样式、标题）、记了新的几步：这几步的快照里也换上排好的这一页 —— 撤销那个小改动只退那个改动，不连排版
    /// 一起退掉（不然交接排出来的版就再也回不来了）。
    private func carryIntoLaterSteps(since pushes: Int) {
        let later = min(undoPushes - pushes, undoStack.count)
        guard later > 0, let current = page else { return }
        for i in undoStack.indices.suffix(later) {
            guard let j = undoStack[i].pages.firstIndex(where: { $0.id == current.id }) else { continue }
            undoStack[i].pages[j] = current
        }
    }

    private func adopt(_ results: [CollageLayout.Scored], scatter: CollageScatterSpec? = nil, recordUndo: Bool = true) {
        guard let best = results.first else {
            setNotice(scatter == nil ? "没解出合适的版式：照片太多或比例差太远，试试换画布比例"
                                     : "散落版没撒出来：照片太多，试试少几张")
            return
        }
        if recordUndo { pushUndo() }
        alternativesScatter = scatter
        applyScored(best)
        alternatives = results
        alternativesPageID = page?.id
        alternativeIndex = 0
        alternativesBatch += 1
        // 悬停着的大图是上一批的第 N 个（优化分析 R15）：「换一批」回来鼠标没动，大图还是旧的，点下去用的却是新一批的
        // 第 N 个。清掉，鼠标再动一下按新的一批重渲。
        hoverAlternative(nil)
        commitEdit()
        renderAlternativeThumbs()
    }

    /// 一个备选落到当前页。
    private func applyScored(_ scored: CollageLayout.Scored) {
        setPage(pageFor(scored, replacing: page))
        selectedItem = nil
    }

    /// 一个备选落到页上会变成什么样 —— 套用和备选缩略图用同一个函数，看到的就是点下去的。
    /// 散落版：自动撒的相纸、胶带换新的；手写字、手动加的贴纸留着（贴在相纸上的跟到同一张照片的新相纸上）；
    /// 网格切过来的文字格变成手写字，网格本身记在页上。
    /// 网格版：换切分树，压字按照片带过去（散落切回来的从记着的网格里带），贴纸、手写字留着；
    /// 散落的撒法也留着，再切散落照原来的撒。
    private func pageFor(_ scored: CollageLayout.Scored, replacing old: CollagePage?) -> CollagePage {
        let canvas = project.canvas
        var out: CollagePage
        if let fresh = scored.items {
            let kept = old.map { itemsKeptForScatter(from: $0) } ?? []
            let items = CollageScatter.merge(fresh: fresh, kept: kept, old: old?.items ?? [], canvas: canvas)
            let grid: CollageNode? = old.flatMap { $0.freeform ? $0.gridRoot : $0.root }
            out = CollagePage(root: scored.root, items: items, freeform: true,
                              scatter: alternativesScatter ?? old?.scatter ?? CollageScatterSpec(), gridRoot: grid)
        } else {
            var root = scored.root
            let overlaySource: CollageNode? = old.flatMap { $0.freeform ? $0.gridRoot : $0.root }
            if let overlaySource {
                root = CollageLayout.carryOverlays(from: overlaySource, into: root)
            }
            let decorations: [CollageItem]
            if let old, old.freeform {
                // 散落 → 网格：相纸和胶带是按散落摆的，不要；变回文字格的字不要（求解时已经带上了）。
                decorations = decorationsForGrid(from: old, consumed: consumedSourceItems(old))
            } else {
                decorations = old?.items ?? []
            }
            out = CollagePage(root: root, items: decorations, freeform: false, scatter: old?.scatter)
        }
        out.id = old?.id ?? out.id
        // 这一页单独设的色调（整页黑白）是页的设置，换一批、换备选都留着。
        out.look = old?.look
        return out
    }

    private func clearAlternatives() {
        alternatives = []
        hoverAlternative(nil)
        alternativeThumbs = []
        alternativesPageID = nil
        alternativesScatter = nil
        alternativeIndex = 0
        alternativesBatch += 1
    }

    /// 备选条的「清空」：这一排全清掉，画布上现在这一版留着（只是不再有备选，不进撤销）。还在算的「换一批」作废，
    /// 免得算完又铺满一排、还把画布换掉。以前没有这个入口，备选只有退出 app 才清得掉。
    func clearAlternativeStrip() {
        cancelSolveIfRunning()
        clearAlternatives()
    }

    /// 备选条右键「从备选里去掉」：只从这一排拿掉这一版，画布不动、不进撤销。拿掉的正是画布上现在这一版时，
    /// 这一排里就没有哪版是现在的样子（不描蓝边），→ 从第一版接着翻。拿光了 = 清空。
    func removeAlternative(_ index: Int) {
        guard thumbsBatch == alternativesBatch, alternatives.indices.contains(index),
              alternativeThumbs.count == alternatives.count else { return }
        guard alternatives.count > 1 else {
            clearAlternativeStrip()
            return
        }
        alternatives.remove(at: index)
        alternativeThumbs.remove(at: index)
        // 后面的往前挪了一位：悬停着的大图对不上号了（R15）。
        hoverAlternative(nil)
        if index == alternativeIndex {
            alternativeIndex = -1
        } else if index < alternativeIndex {
            alternativeIndex -= 1
        }
    }

    func applyAlternative(_ index: Int) {
        guard alternatives.indices.contains(index) else { return }
        guard alternativesPageID == page?.id else {
            clearAlternatives()
            return
        }
        // 点的是上一批的备选、新的一批还在算：用户点的这版说了算，别让新结果回来盖掉。
        cancelSolveIfRunning()
        pushUndo()
        alternativeIndex = index
        applyScored(alternatives[index])
        selection = nil
        commitEdit()
    }

    func nextAlternative() {
        guard !alternatives.isEmpty else {
            if !isSolving { regenerate() }
            return
        }
        applyAlternative((alternativeIndex + 1) % alternatives.count)
    }

    func previousAlternative() {
        guard !alternatives.isEmpty else { return }
        // 现在这一版不在这一排里（-1）：← 到最后一版。
        applyAlternative(alternativeIndex < 0 ? alternatives.count - 1
                                              : (alternativeIndex - 1 + alternatives.count) % alternatives.count)
    }

    func refit() {
        guard let root else { return }
        pushUndo()
        setRoot(CollageLayout.refit(root, context: context))
        commitEdit()
    }

    /// 备选条上鼠标停在第 index 张上（nil = 移开了）：后台渲一张大的，浮在画布底下（CollageAltHoverPreview）。
    /// 和缩略图同一个函数拼页（pageFor），看到的就是点下去的样子。
    func hoverAlternative(_ index: Int?) {
        let hover = workspace.altHover
        hover.token += 1
        guard let index, alternatives.indices.contains(index) else {
            hover.index = nil
            hover.image = nil
            return
        }
        let token = hover.token
        let page = pageFor(alternatives[index], replacing: self.page)
        var snapshot = project
        let hints = self.hints
        let c = project.canvas
        let scale = min(1, 840 / Double(max(c.width, c.height)))
        Task { [weak self] in
            // 鼠标扫过一排时不每张都渲：停住一小会儿才渲。
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard let self, self.workspace.altHover.token == token else { return }
            // 渲好的图装在 LiveBox 里递回来（同 ThumbnailView）：NSImage 在 15.x SDK 里不是 Sendable，发版用 15 SDK 编，
            // 不包一层每处 5 条并发警告（这个文件里几处后台渲小图都这么包）。
            let image = await Task.detached(priority: .userInitiated) { () -> LiveBox<NSImage?> in
                snapshot.pages = [page]
                var opts = CollageRender.Options(scale: scale)
                opts.includeBleed = false
                guard let cg = CollageRender.render(page: page, project: snapshot, hints: hints, options: opts) else { return LiveBox(nil) }
                return LiveBox(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
            }.value.value
            guard self.workspace.altHover.token == token else { return }
            hover.image = image
            hover.index = image == nil ? nil : index
        }
    }

    private func renderAlternativeThumbs() {
        // 和 applyScored 同一个函数拼页：压字、贴纸、手写字都画上，缩略图就是点下去的样子。
        let current = page
        let items = alternatives.map { s -> CollagePage in pageFor(s, replacing: current) }
        let generation = solveGeneration
        let pageID = alternativesPageID
        let batch = alternativesBatch
        var snapshot = project
        let hints = self.hints
        // 备选条上 64pt 高：按长边 150 渲，相册跨页（2:1）只有 75px 高，放到 128px 是糊的 —— 高度也要够。
        let c = project.canvas
        let scale = min(1, max(150 / Double(max(c.width, c.height)), 136 / Double(max(1, c.height))))
        Task { [weak self] in
            let thumbs = await Task.detached(priority: .utility) { () -> LiveBox<[NSImage]> in
                // 渲染失败也占个位：下标必须和 alternatives 一一对应，点第 5 张就是第 5 版。
                LiveBox(items.map { page -> NSImage in
                    snapshot.pages = [page]
                    var opts = CollageRender.Options(scale: scale)
                    opts.includeBleed = false
                    guard let cg = CollageRender.render(page: page, project: snapshot, hints: hints, options: opts) else {
                        return NSImage(size: NSSize(width: 60, height: 60))
                    }
                    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                })
            }.value.value
            guard let self, self.solveGeneration == generation, self.alternativesPageID == pageID,
                  self.alternativesBatch == batch, self.alternatives.count == thumbs.count else { return }
            self.alternativeThumbs = thumbs
            self.thumbsBatch = batch
        }
    }

    // MARK: - 一键成套

    /// 一键成套：后台生成一整套，落下来替换当前工程（一步撤销）。生成期间套了模板、撤销、换了场次 = 作废。
    /// 还没做的（生成返回 nil）只提示，不动工程、不记撤销。`then`：落下来（或作废、没生成）之后（命令行等它）。
    /// coverStep：「换封面」（出一期）在主图候选里往后轮几张（0 = 照常出一套）。
    func applyKit(_ kit: CollageKitID, coverStep: Int = 0, then: (() -> Void)? = nil) {
        let done: ((KitOutcome) -> Void)? = then.map { t in { (_: KitOutcome) in t() } }
        applyKit(kit, coverStep: coverStep, outcome: done)
    }

    /// 一键成套的结局（实时桥要分清，DESIGN §10.6「STEP 1 不做了」第 1 条）：只看撤销计数分不出「被作废」和
    /// 「没出来 / 没变化」（都是 +0）。
    enum KitOutcome: Equatable {
        /// 落下来了（一步撤销）。
        case landed
        /// 和现在的一样，工程没动。
        case unchanged
        /// 托盘（和这一场）里没有能用的照片，没出来。
        case notGenerated
        /// 算的时候被作废：用户做了会整页换掉的操作，或者换了场次。没落地、没记撤销。
        case superseded(SupersededBy)
    }

    enum SupersededBy: Equatable {
        case userEdit, sessionSwitched
    }

    /// 带结局的版本：`outcome` 在每种结局里恰好调一次（托盘空时直接调，其余在落地任务的 defer 里）。
    /// 界面和命令行走上面 `then:` 那个，调的是同一份实现。
    /// budget：整本婚礼相册的目标跨页数（MCP collage_run_kit 的 spreads，F06）跟着这一套一起落（同一步撤销）。
    func applyKit(_ kit: CollageKitID, coverStep: Int = 0, budget: CollageBudgetChange = .keep,
                  outcome: ((KitOutcome) -> Void)?) {
        let items = batch?.items ?? []
        let facts = batch.map { CollageBridge.Facts(batch: $0) } ?? CollageBridge.Facts()
        guard !project.photos.isEmpty || !items.isEmpty else {
            setNotice("托盘是空的：先带照片进来")
            outcome?(.notGenerated)
            return
        }
        // 整本婚礼相册排的是跨页：先退出封面编辑（同自动编排）。出一期、按卷出印样落下来是单张拼图，工程的 didSet 自己退出。
        if kit == .weddingAlbum { setEditingCover(false) }
        cancelPendingSolve()
        solveSeed &+= 1
        var base = project
        if case .set(let b) = budget { base.albumBudget = b?.normalized }
        let context = CollageKits.Context(project: base, tray: base.photos, batchItems: { items }, facts: facts,
                                          hints: hints, seed: solveSeed, coverStep: coverStep)
        let busy = "成套「\(kit.name)」…"
        busyText = busy
        let ticket = beginSolve()
        // 测试宿主的 test.delay_next：这一次算完以后、落地之前多等一会儿（GUI 从不设，永远是 0）
        let delay = testKitLandingDelay
        testKitLandingDelay = 0
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { kit.generate(context) }.value
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            var end = KitOutcome.superseded(.sessionSwitched)
            defer { outcome?(end) }
            guard let self, self.sessionToken == ticket.session else { return }
            if self.busyText == busy { self.busyText = nil }
            end = .superseded(.userEdit)
            guard ticket.generation == self.solveGeneration else { return }
            self.isSolving = false
            guard var generated = result, !generated.pages.isEmpty else {
                end = .notGenerated
                // 三套都做好了：没出来是因为没有能用的照片（整本婚礼相册只编托盘里的，不从这一场借）。
                let why = kit == .weddingAlbum && self.project.photos.isEmpty
                    ? "按托盘里的照片编：托盘是空的，先带精选进来" : "托盘（和这一场）里没有能用的照片"
                self.setNotice("「\(kit.name)」没出来：\(why)，工程没动")
                return
            }
            // 方案栏照现在的：算的这几秒里用户可能又存了一个（成套拿的是开始那一刻的工程）。
            generated.variants = self.project.variants
            // 什么都没变（「换封面」没有别的主图候选、同一套又出一遍）：不记撤销，说一声。
            guard generated != self.project else {
                end = .unchanged
                self.setNotice(coverStep > 0 ? "「换封面」：没有别的主图候选，封面没换" : "「\(kit.name)」：和现在的一样，工程没动")
                return
            }
            end = .landed
            // 出一期、按卷出印样落下来是单张：整本相册先存成方案，切回相册照原来的册子画布。
            var keptNote: String?
            if generated.mode != .album, self.isAlbum {
                let spreads = self.project.pages.count
                let albumCanvas = self.project.canvas
                let kept = self.keepAlbumBeforeReplacing()
                keptNote = self.keptAlbumNote(kept, spreads: spreads)
                if case .saved = kept { self.activeVariantID = nil }
                generated.variants = self.project.variants
                generated.albumCanvas = albumCanvas
            }
            self.pushUndo()
            if generated.watermark != self.project.watermark { self.watermarkRevision += 1 }
            self.project = generated
            self.pageIndex = 0
            if generated.mode == .single, let first = generated.pages.first {
                self.layoutStyle = first.freeform ? .scatter : .grid
                self.scheduleStateSave()
            }
            self.clearAlternatives()
            self.selection = nil
            self.selectedItem = nil
            // fine-art 编排的成套相册（整本婚礼相册）：没上版的（同一场只留精选、相似拿掉的；废片不算）在托盘里标「拿掉」，
            // 和「自动编排」一样。别的成套（单张、印样……）没有「拿掉」这回事，照旧清空。
            let used = generated.usedPhotoIDs
            self.albumDropped = generated.mode == .album && generated.albumTheme == .fineArt
                ? generated.photos.filter { !used.contains($0.id) && ($0.verdict != .reject || $0.clientPick) } : []
            self.commitEdit()
            // 成套可能带进托盘里没有的照片（印样的废片、整场的帧）：补算路人信息。
            self.computeHints(for: generated.photos)
            let unit = generated.mode == .album ? "个跨页" : "页"
            let cover = coverStep > 0 ? CollageStyleFashion.coverPhotoID(generated) : nil
            self.setNotice((cover.map { "「换封面」：封面换成 \($0)（不满意可以撤销）" }
                            ?? "「\(kit.name)」：\(generated.pages.count) \(unit)（不满意可以撤销）")
                           + (keptNote.map { "。" + $0 } ?? ""))
        }
    }

    // MARK: - 模板

    var allTemplates: [CollageTemplate] { CollageTemplates.builtin + userTemplates }

    /// 套模板：照片 = 当前页上的（不够就从托盘按分数补）。模板带的画布/样式一起换上。
    func applyTemplate(_ template: CollageTemplate) {
        var ids = Self.unique(page?.photoIDs ?? [])
        if template.contactSheet != nil {
            // 印样：托盘的照片按拍摄先后排成一卷（不按分数挑；相册里别的跨页用了的不拿；跨页上放在右页）。
            ids = contactPool.map(\.id)
        } else if ids.count < template.photoSlots {
            // 相册：别的跨页已经用了的不拿（同一张不能出现在两个跨页上）。
            let used = Set(ids).union(isAlbum ? usedPhotoIDs : [])
            let extra = project.photos.filter { !used.contains($0.id) }.sorted { $0.score > $1.score }
            ids += extra.prefix(template.photoSlots - ids.count).map(\.id)
        }
        let map = photoMap
        let photos = ids.compactMap { map[$0] }
        cancelPendingSolve()
        pushUndo()
        // 相册的样式是整本共用的：套模板只换这一页的版式，不把其他跨页的底色、色调一起改了。单张模式里有好几页的
        // （出一期四页、按卷出印样一卷一页）同样：画布、样式是整套共用的，只换这一页 —— 以前在第 2 页套报纸风，
        // 没动过的封面也成了网点米色纸。
        let shared = isAlbum || project.pages.count > 1
        let otherCanvas: Bool = template.canvas.map { $0 != project.canvas } ?? false
        let otherStyle: Bool = template.style.map { $0 != project.style } ?? false
        let keptLook = !isAlbum && shared && (otherCanvas || otherStyle)
        if let canvas = template.canvas, !shared { project.canvas = canvas }
        if let style = template.style, !shared { project.style = style }
        solveSeed &+= 1
        var newPage = CollageTemplates.apply(template, photos: photos, context: context, seed: solveSeed)
        newPage.id = page?.id ?? newPage.id
        // 版式、压字跟模板走；这一页、这几张照片单独设的色调（整页黑白、彩色里那张黑白）留着。
        if newPage.look == nil { newPage.look = page?.look }
        if let old = page, !old.freeform, !newPage.freeform {
            newPage.root = CollageLayout.carryCellLooks(from: old.root, into: newPage.root)
        }
        setPage(newPage)
        if !isAlbum {
            layoutStyle = newPage.freeform ? .scatter : .grid
            scheduleStateSave()
        }
        clearAlternatives()
        selection = nil
        selectedItem = nil
        commitEdit()
        // 印样模板：一页最多一卷（或模板给的格数），托盘多出来的说一声。
        let dropped = template.contactSheet == nil ? 0 : photos.count - (newPage.contactSheet?.frames.count ?? 0)
        // 婚礼相册的跨页模板在单张模式里套：画布换成了 30×30 跨页，画布菜单里没有它 —— 说一声该去哪排整本。
        let spreadInSingle = !shared && template.category == CollageStyleFineArt.category
        let others = project.pages.count - 1
        setNotice("已套用「\(template.name)」" + (isAlbum && template.style != nil ? "（相册里只换版式，样式整本统一）" : "")
                  + (keptLook ? "（这一套有 \(others + 1) 页：只换这一页的版式，画布和样式各页共用、没跟着模板换，"
                     + "别的 \(others) 页没动；要整套换样式用「样式」里的预设）" : "")
                  + (dropped > 0 ? "（这一页放不下的 \(dropped) 张没上）" : "")
                  + (spreadInSingle ? "（这是相册跨页模板，画布换成了 30×30cm 跨页；排整本婚礼相册请切到「相册」模式）" : ""))
    }

    /// 和内置模板重名的用户模板自动加后缀：列表按名字当 id，重名会让 SwiftUI 列表错乱。
    private func userTemplateName(_ name: String) -> String {
        let builtin = Set(CollageTemplates.builtin.map(\.name))
        return builtin.contains(name) ? name + "（我的）" : name
    }

    func saveTemplate(named name: String, fitAspects: Bool) {
        let trimmed = userTemplateName(name.trimmingCharacters(in: .whitespaces))
        guard !trimmed.isEmpty, let page else { return }
        let t = CollageTemplates.template(from: page, name: trimmed, style: project.style,
                                          canvas: isAlbum ? nil : project.canvas, aspect: project.canvas.aspect,
                                          fitAspects: fitAspects)
        userTemplates.removeAll { $0.name == trimmed }
        userTemplates.append(t)
        userTemplates.sort { $0.name < $1.name }
        flushStateSave(force: true)
        setNotice("模板「\(trimmed)」已保存")
    }

    func deleteTemplate(_ name: String) {
        userTemplates.removeAll { $0.name == name }
        flushStateSave(force: true)
    }

    func exportTemplates(to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(userTemplates).write(to: url, options: .atomic)
            setNotice("导出 \(userTemplates.count) 个模板")
        } catch {
            lastError = "模板导出失败: \(error.localizedDescription)"
        }
    }

    func importTemplates(from url: URL) {
        guard let data = try? Data(contentsOf: url) else {
            lastError = "读不了模板文件"
            return
        }
        var incoming: [CollageTemplate] = []
        if let list = try? JSONDecoder().decode([CollageTemplate].self, from: data) {
            incoming = list
        } else if let one = try? JSONDecoder().decode(CollageTemplate.self, from: data) {
            incoming = [one]
        }
        guard !incoming.isEmpty else {
            lastError = "不是拼图模板文件"
            return
        }
        for var t in incoming {
            t.name = userTemplateName(t.name)
            userTemplates.removeAll { $0.name == t.name }
            userTemplates.append(t)
        }
        userTemplates.sort { $0.name < $1.name }
        flushStateSave(force: true)
        setNotice("导入 \(incoming.count) 个模板")
    }

    // MARK: - 编辑（全部可撤销）

    private func setRoot(_ root: CollageNode) {
        // 编辑封面：写进封面那块的树（pages 不动）。
        if editingCover, project.bookCover != nil {
            project.bookCover?.front = root
            return
        }
        if project.pages.isEmpty {
            project.pages = [CollagePage(root: root)]
            pageIndex = 0
        } else if project.pages.indices.contains(pageIndex) {
            project.pages[pageIndex].root = root
        }
    }

    /// 整页换掉（版式 + 图层 + 是不是散落版）；没有页就新建一页。同一页（同一个 id：换一批、换备选、套模板、切网格 / 散落）
    /// 落下来还锁着（S5：锁的是编排，不是这一页的样子）。
    private func setPage(_ newPage: CollagePage) {
        // 编辑封面：只收切分树（封面没有散落版、印样、图层）。
        if editingCover, project.bookCover != nil {
            if !newPage.freeform, newPage.contactSheet == nil { project.bookCover?.front = newPage.root }
            return
        }
        if project.pages.isEmpty {
            project.pages = [newPage]
            pageIndex = 0
        } else if project.pages.indices.contains(pageIndex) {
            var p = newPage
            if p.id == project.pages[pageIndex].id { p.locked = project.pages[pageIndex].locked }
            project.pages[pageIndex] = p
        }
    }

    private func mutateRoot(coalesce: Bool = false, key: AnyHashable? = nil, _ body: (CollageNode) -> CollageNode) {
        guard let root else { return }
        cancelSolveIfRunning()
        pushUndo(coalesce: coalesce, key: key)
        setRoot(body(root))
        commitEdit()
    }

    func swap(_ a: [Int], _ b: [Int]) {
        mutateRoot { CollageLayout.swapLeaves($0, a, b) }
        selection = b
    }

    /// 把一个格子挪到另一个格子的边上（劈开插入），原位置回流。
    func move(from source: [Int], to target: [Int], edge: CollageLayout.Edge) {
        guard source != target, let root, var cell = root.node(at: source)?.cell,
              root.node(at: target)?.isLeaf == true else { return }
        cell.crop = nil
        cell.locked = false
        // 先插后删。target 是叶子、source 是另一片叶子，所以插入只改写 target 自己那一格，
        // source 的路径不变；删 source 时它的兄弟子树（可能含刚插入的格子）整体上移。
        let inserted = CollageLayout.insert(cell, at: target, edge: edge, into: root)
        pushUndo()
        setRoot(CollageLayout.remove(at: source, from: inserted, canvas: editCanvas))
        selection = nil
        commitEdit()
    }

    /// 托盘里的照片拖到格子上：中间 = 替换，边上 = 劈开插入。已经在版里的照片 = 挪过去。
    func place(photoID: String, at target: [Int], edge: CollageLayout.Edge?) {
        // 编辑封面：放进封面那块（不管跨页的规矩，见 placeOnCover）。
        if editingCover { return placeOnCover(photoID: photoID, at: target, edge: edge) }
        // 画布收的是纯文本拖放：别的 app 拖进来一段字不能当成照片 id。
        guard photoMap[photoID] != nil else { return }
        if isContactSheet {
            addContactFrame(photoID)
            return
        }
        guard let root, !isFreeform else {
            if isFreeform { addPhotoItem(photoID, at: CGPoint(x: 0.5, y: 0.5)) } else { layoutFresh(photoIDs: [photoID]) }
            return
        }
        if let existing = root.leafPaths().first(where: { root.node(at: $0)?.cell?.photoID == photoID }) {
            if let edge {
                move(from: existing, to: target, edge: edge)
            } else {
                swap(existing, target)
            }
            return
        }
        // F5：相册里同一张不能上两个跨页（以前只查这一页，拖托盘能把别的跨页上的照片再放一次，MCP 会拒）。
        if refuseOtherSpreads([photoID]) { return }
        // F1：全空的跨页（「+」新开的、照片都挪走了的）：按这张照片重新求解这一页 —— 竖图放一页完整显示，够宽的横图
        // 中缝没脸才铺满跨页（CollageLayout.solve 单张那一支）。以前平铺对裱整页一格，竖图被裁成 2:1、脸压中缝。
        // 一张照片不用搜（求解器单张那一支是定的），当场落下来：拖进去马上看得到，命令行的 place 也不用等。
        if isAlbum, let page, Self.isBlankSpread(page), let photo = photoMap[photoID],
           let scored = CollageLayout.solve(CollageLayout.Request(photos: [photo], context: context, tries: 1, keep: 1)).first {
            cancelSolveIfRunning()
            pushUndo()
            applyScored(scored)
            clearAlternatives()
            selection = nil
            commitEdit()
            return
        }
        if let edge {
            mutateRoot { CollageLayout.insert(CollageCell.photo(photoID), at: target, edge: edge, into: $0) }
        } else if root.isLeaf, root.cell?.kind != .text, !project.canvas.allowsCrossFold {
            // 胶装跨页整页只有一个格：照片放右页，左页留空格（放进整页那一格就横跨中缝了）。
            mutateRoot { _ in
                var out = CollageLayout.blankRoot(for: project.canvas)
                out.update(at: [1]) { $0.cell = CollageCell.photo(photoID) }
                return out
            }
            selection = [1]
        } else {
            mutateRoot { r in
                var out = r
                out.update(at: target) { node in
                    var cell = node.cell ?? CollageCell()
                    cell.kind = .photo
                    cell.photoID = photoID
                    cell.text = nil
                    cell.crop = nil
                    node.cell = cell
                }
                return out
            }
            selection = target
        }
    }

    func removeCell(_ path: [Int]) {
        guard let root else { return }
        if root.isLeaf {
            mutateRoot { _ in CollageLayout.blankRoot(for: editCanvas) }
        } else {
            mutateRoot { CollageLayout.remove(at: path, from: $0, canvas: editCanvas) }
        }
        selection = nil
        cropEditing = false
    }

    func flipGutter(_ path: [Int]) {
        mutateRoot { CollageLayout.flip(at: path, in: $0) }
    }

    /// 拖缝：开始时记一次撤销，拖动中只改 ratio 不进撤销栈。
    func beginContinuousEdit() {
        cancelSolveIfRunning()
        pushUndo(coalesce: false)
        continuousEditDepth += 1
    }

    func setRatio(_ ratio: Double, at path: [Int]) {
        guard let root else { return }
        setRoot(CollageLayout.setRatio(ratio, at: path, in: root))
        scheduleProjectSave()
        setNeedsRender()
    }

    func endContinuousEdit() {
        continuousEditDepth = max(0, continuousEditDepth - 1)
        commitEdit()
    }

    private func updateSelectedCell(coalesce: Bool = false, key: AnyHashable? = nil, _ body: (inout CollageCell) -> Void) {
        guard let selection else { return }
        mutateRoot(coalesce: coalesce, key: key) { r in
            var out = r
            out.update(at: selection) { node in
                guard var cell = node.cell else { return }
                body(&cell)
                node.cell = cell
            }
            return out
        }
    }

    func setFraming(_ framing: CollageFraming) {
        updateSelectedCell { cell in
            cell.framing = framing
            cell.crop = nil
            cell.contain = false
            // 自己选过景别：关掉人物挡字时不再换回自动。
            cell.coverAuto = false
        }
    }

    func setShape(_ shape: CollageShape?) { updateSelectedCell { $0.shape = shape } }
    func setContain(_ on: Bool) {
        updateSelectedCell { cell in
            cell.contain = on
            if on { cell.crop = nil } else { cell.containBlur = false }
        }
    }

    /// 完整显示时四周用这张照片自己的模糊填（打开它就是完整显示）。
    func setContainBlur(_ on: Bool) {
        updateSelectedCell { cell in
            cell.containBlur = on
            if on {
                cell.contain = true
                cell.crop = nil
            }
        }
    }
    func toggleLock() { updateSelectedCell { $0.locked.toggle() } }
    func resetCrop() { updateSelectedCell { $0.crop = nil } }

    /// 裁切模式下拖动/缩放：整个裁切模式只记一次撤销（第一次真的改动时）。中心夹到有效
    /// 范围里 —— 渲染器反正会夹，不夹就会存一个越界的中心，之后的拖动/方向键有一段没反应。
    func setCrop(_ crop: CollageCropOverride, at path: [Int]) {
        guard let root, let frame = geometry.frames.first(where: { $0.path == path }),
              let id = frame.cell.photoID, let photo = photoMap[id] else { return }
        let zoom = min(8, max(1, crop.zoom))
        let maxW = CollageCrop.maxWindow(photoAspect: photo.aspect,
                                         cellAspect: CollageCrop.aspect(of: photoArea(for: frame)))
        let halfW = maxW.w / zoom / 2
        let halfH = maxW.h / zoom / 2
        let clamped = CollageCropOverride(cx: min(1 - halfW, max(halfW, crop.cx)),
                                          cy: min(1 - halfH, max(halfH, crop.cy)), zoom: zoom)
        if cropEditing, cropUndoPending {
            cancelSolveIfRunning()
            pushUndo()
            cropUndoPending = false
        }
        var out = root
        out.update(at: path) { node in
            node.cell?.crop = clamped
            node.cell?.contain = false
        }
        setRoot(out)
        scheduleProjectSave()
        setNeedsRender()
    }

    func enterCropEdit(_ path: [Int]) {
        guard root?.node(at: path)?.cell?.kind == .photo else { return }
        selection = path
        cropUndoPending = true
        cropEditing = true
    }

    func exitCropEdit() {
        guard cropEditing else { return }
        cropEditing = false
        let changed = !cropUndoPending
        cropUndoPending = false
        if changed { commitEdit() }
    }

    /// 换页、换场次之前：裁切模式里的改动先落盘（以前直接把 cropEditing 置 false，平移过的
    /// 裁切从来没排过保存，退出就丢）。
    private func finishCropEditForNavigation() {
        guard cropEditing else { return }
        cropEditing = false
        if !cropUndoPending { scheduleProjectSave() }
        cropUndoPending = false
    }

    /// 当前取景 → 手动裁切的起点（进入裁切模式后第一下拖动用）。
    func cropBaseline(for frame: CollageLayout.Frame) -> CollageCropOverride? {
        if let crop = frame.cell.crop { return crop }
        guard let id = frame.cell.photoID, let photo = photoMap[id], let w = window(for: frame) else { return nil }
        let maxW = CollageCrop.maxWindow(photoAspect: photo.aspect,
                                         cellAspect: CollageCrop.aspect(of: photoArea(for: frame)))
        let zoom = max(1, maxW.w / max(1e-6, w.w))
        return CollageCropOverride(cx: w.x + w.w / 2, cy: w.y + w.h / 2, zoom: zoom)
    }

    /// 文字框每敲一个字都会进来：0.6 秒内的连续修改只记一次撤销。按路径写回，而且那一格
    /// 必须还是文字格 —— 点了别的格子之后文字框迟到的提交，不能把那张照片格改成文字。
    func updateText(_ text: CollageText, at path: [Int]) {
        guard let root, root.node(at: path)?.cell?.kind == .text else { return }
        mutateRoot(coalesce: true) { r in
            var out = r
            out.update(at: path) { node in node.cell?.text = text }
            return out
        }
    }

    /// 文字编辑器的写回：文字格、照片上的字、自由图层里的字。目标已经不是原来那种了
    /// （点了别的格子之后迟到的提交）就什么都不做。
    func updateText(_ text: CollageText, target: CollageTextTarget) {
        switch target {
        case .cell(let path, let pageID):
            // 相册切了跨页：迟到的提交不能写进别页同一路径上的文字格。
            guard page?.id == pageID else { return }
            updateText(text, at: path)
        case .overlay(let path, let photoID, let pageID, let index):
            // 换一批之后压字跟着照片走了：路径上已经是另一张照片，迟到的提交不能写到它的字上。
            guard page?.id == pageID, let cell = root?.node(at: path)?.cell, cell.overlays.indices.contains(index),
                  cell.photoID == photoID else { return }
            updateOverlay(at: path, index: index, coalesce: true) { $0.text = text }
        case .item(let id):
            guard page?.items.contains(where: { $0.id == id && $0.kind == .text }) == true else { return }
            updateItem(id, coalesce: true) { $0.text = text }
        }
    }

    /// 一行字套花字预设（点一下记一步撤销）。照片上的字：预设换了字色就把深浅从「自动」定成跟它一致 ——
    /// 不然点了「白字黑边」，亮天空上又被自动翻成黑字白边。
    func applyTextEffect(_ preset: CollageTextEffects.Preset, line index: Int, target: CollageTextTarget) {
        switch target {
        case .cell(let path, let pageID):
            guard page?.id == pageID, root?.node(at: path)?.cell?.kind == .text,
                  var t = root?.node(at: path)?.cell?.text, t.lines.indices.contains(index) else { return }
            preset.apply(&t.lines[index])
            let updated = t
            mutateRoot { r in
                var out = r
                out.update(at: path) { node in node.cell?.text = updated }
                return out
            }
        case .overlay(let path, let photoID, let pageID, let block):
            guard page?.id == pageID, let cell = root?.node(at: path)?.cell, cell.photoID == photoID,
                  cell.overlays.indices.contains(block), cell.overlays[block].text.lines.indices.contains(index)
            else { return }
            updateOverlay(at: path, index: block) { o in
                preset.apply(&o.text.lines[index])
                if let tone = preset.tone { o.tone = tone }
            }
        case .item(let id):
            guard let item = page?.items.first(where: { $0.id == id && $0.kind == .text }),
                  var t = item.text, t.lines.indices.contains(index) else { return }
            preset.apply(&t.lines[index])
            let updated = t
            updateItem(id) { $0.text = updated }
        }
    }

    // MARK: - 照片上的字

    /// 换掉第 index 个字块；nil = 删掉它（后面的往前挪，第一个删了第二个就成了刊头）；index 超出 = 加在最后。
    func setOverlay(_ overlay: CollageOverlay?, at path: [Int], index: Int = 0) {
        guard root?.node(at: path)?.cell?.kind == .photo else { return }
        mutateRoot { r in
            var out = r
            out.update(at: path) { node in
                guard var cell = node.cell else { return }
                var list = cell.overlays
                if let overlay {
                    if list.indices.contains(index) { list[index] = overlay } else { list.append(overlay) }
                } else if list.indices.contains(index) {
                    list.remove(at: index)
                }
                cell.overlays = list
                node.cell = cell
            }
            return out
        }
        let count = root?.node(at: path)?.cell?.overlays.count ?? 0
        if overlayIndex >= count { overlayIndex = max(0, count - 1) }
    }

    /// 在这张照片上再加一个字块（摆在已有字块之后、让着它们），并切到它。
    func addOverlay(_ overlay: CollageOverlay, at path: [Int]) {
        guard let cell = root?.node(at: path)?.cell, cell.kind == .photo else { return }
        let index = cell.overlays.count
        setOverlay(overlay, at: path, index: index)
        if selection == path { overlayIndex = index }
    }

    func updateOverlay(at path: [Int], index: Int = 0, coalesce: Bool = false,
                       _ body: (inout CollageOverlay) -> Void) {
        guard let list = root?.node(at: path)?.cell?.overlays, list.indices.contains(index) else { return }
        let current = list[index]
        var overlay = current
        body(&overlay)
        // 点的是已经选中的那一项：不记空撤销、不清重做栈。
        guard overlay != current else { return }
        let updated = overlay
        mutateRoot(coalesce: coalesce) { r in
            var out = r
            out.update(at: path) { node in
                guard var cell = node.cell, cell.overlays.indices.contains(index) else { return }
                cell.overlays[index] = updated
                node.cell = cell
            }
            return out
        }
    }

    /// 人物挡字开关（第 index 块字在人后 / 人前）。打开时这一格还是「自动」取景、没手动裁过，就顺手换成「封面」
    /// 取景（头顶压进刊头），同一步撤销，并记下是顺手换的（coverAuto）；关掉时，别的字块也都不在人后、还是
    /// 那个没裁过的封面取景，就换回自动（用户自己选的封面不动）。
    func setOverlayLayer(_ layer: CollageTextLayer, at path: [Int], index: Int = 0) {
        guard let cell = root?.node(at: path)?.cell, cell.overlays.indices.contains(index),
              cell.overlays[index].layer != layer else { return }
        let fixed = cell.overlays[index].anchor != .auto && !cell.overlays[index].anchor.isSide
        let autoCover = layer == .behindSubject && fixed && cell.framing == .auto && cell.crop == nil && !cell.contain
        let othersBehind = cell.overlays.indices.contains { $0 != index && cell.overlays[$0].layer == .behindSubject }
        let backToAuto = layer == .front && cell.coverAuto && cell.framing == .cover && cell.crop == nil
            && !cell.contain && !othersBehind
        mutateRoot { r in
            var out = r
            out.update(at: path) { node in
                guard var c = node.cell, c.overlays.indices.contains(index) else { return }
                c.overlays[index].layer = layer
                if autoCover {
                    c.framing = .cover
                    c.coverAuto = true
                }
                if backToAuto {
                    c.framing = .auto
                    c.coverAuto = false
                }
                node.cell = c
            }
            return out
        }
    }

    /// 抠图格：只画主体，背景透出页面（nil = 照常画整张）。coalesce = 白边、投影滑杆拖动中（一次拖动记一步撤销）。
    func setCutout(_ cutout: CollageCutout?, at path: [Int], coalesce: Bool = false) {
        guard let cell = root?.node(at: path)?.cell, cell.kind == .photo, cell.cutout != cutout else { return }
        mutateRoot(coalesce: coalesce) { r in
            var out = r
            out.update(at: path) { node in node.cell?.cutout = cutout }
            return out
        }
    }

    // MARK: - 暗房

    /// 打开暗房（色调面板的「进暗房…」）。在裁切就先退出裁切。
    func openDarkroom() {
        guard darkroom == nil else { return }
        if cropEditing { exitCropEdit() }
        darkroom = CollageDarkroom(store: self)
    }

    func closeDarkroom() {
        let wasOpen = darkroom != nil
        darkroom?.stop()
        darkroom = nil
        guard wasOpen else { return }
        // 暗房里攒着没渲的画布预览、页条和方案缩略图（setNeedsRender、schedulePageThumbs）：回到拼图页就补上。
        if renderDirty { setNeedsRender() }
        if thumbsDeferred {
            thumbsDeferred = false
            schedulePageThumbs()
        }
    }

    /// 自检用：整份换成合成的工程（不进撤销、不存盘），撤销栈清空。
    func loadForTesting(_ p: CollageProject) {
        project = p
        // 合成工程的照片路径大多不在盘上：导出前检查的「原图读不了」默认当成都读得了（要测它的自己设 testUnreadableOriginals，
        // 设 nil = 按盘查）。
        testUnreadableOriginals = []
        pageIndex = 0
        selection = nil
        undoStack.removeAll()
        redoStack.removeAll()
        // 上一份合成工程还没回来的精排：页 id 是同一批（自检反复 load 同一份），不能落到这一份上。
        pendingRefines.removeAll()
        refineEpoch += 1
    }

    /// 自检：托盘里这几张按「拼图 (N)」那一路（F3）排进新跨页（不经批量页、不读照片）。
    func layoutRequestedForTesting(_ ids: [String]) {
        layoutRequested(ids)
    }

    /// 命令行合成数据：直接改托盘里这张照片的人脸框（验多人合影的退让；不进撤销，重新载入就恢复）。
    func overrideFacesForTesting(_ id: String, faces: [[Double]]) -> Bool {
        guard let i = project.photos.firstIndex(where: { $0.id == id }) else { return false }
        project.photos[i].faces = faces.filter(CollageCrop.isValidBox)
        hints[id]?.headTop = nil
        setNeedsRender()
        return true
    }

    /// 拖字：开始记一次撤销（beginContinuousEdit），拖动中只改位置。
    func setOverlayPosition(x: Double, y: Double, at path: [Int], index: Int = 0) {
        guard let root, let list = root.node(at: path)?.cell?.overlays, list.indices.contains(index) else { return }
        var overlay = list[index]
        // 第一次拖：把按位置定下的对齐（右上角 = 右对齐）存进字里，拖起来不会突然换对齐。
        if overlay.anchor != .custom, !overlay.text.vertical,
           let frame = geometry.frames.first(where: { $0.path == path }),
           let placed = overlayPlacement(for: frame, index: index) {
            overlay.text.alignH = placed.text.alignH
        }
        overlay.anchor = .custom
        overlay.x = min(1, max(0, x))
        overlay.y = min(1, max(0, y))
        var out = root
        let moved = overlay
        out.update(at: path) { node in
            guard var cell = node.cell, cell.overlays.indices.contains(index) else { return }
            cell.overlays[index] = moved
            node.cell = cell
        }
        setRoot(out)
        scheduleProjectSave()
        setNeedsRender()
    }

    // MARK: - 自由图层（相纸、胶带、贴纸、手写字）

    func selectItem(_ id: UUID?) {
        if cropEditing { exitCropEdit() }
        selectedItem = id
    }

    /// `createPage`：还没有页（空画布上加贴纸）就按当前网格/散落偏好建一页 —— 和加贴纸算同一步撤销
    /// （相册的跨页由编排决定，建的一律是网格页）。
    /// `moved`：改的是哪一个图层 —— 贴纸自己被挪、被转了，要按新位置重新记它贴在哪张相纸上。
    private func mutateItems(coalesce: Bool = false, createPage: Bool = false, moved: UUID? = nil,
                             _ body: (inout [CollageItem]) -> Void) {
        cancelSolveIfRunning()
        if project.pages.isEmpty, createPage {
            pushUndo(coalesce: coalesce)
            project.pages = [layoutStyle == .scatter && !isAlbum
                ? CollagePage(root: .leaf(CollageCell()), items: [], freeform: true, scatter: CollageScatterSpec())
                : CollagePage(root: CollageLayout.blankRoot(for: project.canvas))]
            pageIndex = 0
        } else {
            guard project.pages.indices.contains(pageIndex) else { return }
            pushUndo(coalesce: coalesce)
        }
        body(&project.pages[pageIndex].items)
        project.pages[pageIndex].items = CollageItems.normalized(project.pages[pageIndex].items, moved: moved,
                                                                 canvas: project.canvas)
        commitEdit()
    }

    func updateItem(_ id: UUID, coalesce: Bool = false, _ body: (inout CollageItem) -> Void) {
        guard let current = page?.items.first(where: { $0.id == id }) else { return }
        var probe = current
        body(&probe)
        // 点的是已经选中的那一项：不记空撤销、不清重做栈。
        guard probe != current else { return }
        mutateItems(coalesce: coalesce, moved: id) { items in
            guard let i = items.firstIndex(where: { $0.id == id }) else { return }
            body(&items[i])
        }
    }

    /// 拖动、旋转、缩放过程中：不进撤销栈（开始时 beginContinuousEdit 记一次）。贴在相纸上的贴纸
    /// 跟着相纸一起动；拖的是贴纸本身就重新记它贴在哪儿。
    func setItemGeometry(_ id: UUID, _ body: (inout CollageItem) -> Void) {
        guard project.pages.indices.contains(pageIndex),
              let index = project.pages[pageIndex].items.firstIndex(where: { $0.id == id }) else { return }
        body(&project.pages[pageIndex].items[index])
        project.pages[pageIndex].items = CollageItems.normalized(project.pages[pageIndex].items, moved: id,
                                                                 canvas: project.canvas)
        scheduleProjectSave()
        setNeedsRender()
    }

    /// 新贴纸：选中了一张相纸，胶带、回形针贴在它上沿（之后跟着它走）；网格版选中了照片格，胶带贴在
    /// 那一格的上沿；否则放在画布上方或中间（相册放右半页 —— 正中是中缝）。稍微斜一点才像贴上去的。
    func addSticker(_ kind: CollageSticker) {
        var item = CollageItem(kind: .sticker)
        item.sticker = kind
        item.color = kind.defaultColor
        item.width = kind.defaultSize.w
        item.height = kind.defaultSize.h
        item.rotation = kind == .postmark ? -8 : (kind.isTape ? -6 : 0)
        if kind == .label || kind == .barcode { item.label = "{date}" }
        let canvas = project.canvas
        let short = canvas.shortSide
        if kind == .greasePencil, let anchor = selectedItemValue, anchor.kind == .photo {
            // 油性笔圈：圈住选中的那张相纸（外接椭圆 ≈ 相纸 × 1.4，跟着它的角度）。
            let half = CollageItems.size(anchor, canvas: canvas)
            item.cx = anchor.cx
            item.cy = anchor.cy
            item.width = min(1.2, Double(half.width) * item.mark.frameScale / short)
            item.height = min(1.2, Double(half.height) * item.mark.frameScale / short)
            item.rotation = anchor.rotation
        } else if kind == .greasePencil, !isFreeform, let path = selection,
                  let frame = geometry.frames.first(where: { $0.path == path }), frame.cell.kind == .photo {
            // 网格版选中了照片格：圈住那一格。
            let r = frame.rect.cgRect
            item.cx = Double(r.midX) / Double(canvas.width)
            item.cy = Double(r.midY) / Double(canvas.height)
            item.width = min(1.2, Double(r.width) * item.mark.frameScale / short)
            item.height = min(1.2, Double(r.height) * item.mark.frameScale / short)
        } else if kind.isTape || kind == .clip, let anchor = selectedItemValue, anchor.kind == .photo {
            let t = CollageItems.transform(anchor, canvas: canvas)
            let half = CollageItems.size(anchor, canvas: canvas)
            let p = CGPoint(x: kind == .clip ? half.width * 0.3 : 0, y: -half.height / 2).applying(t)
            item.cx = Double(p.x) / Double(canvas.width)
            item.cy = Double(p.y) / Double(canvas.height)
            item.rotation = anchor.rotation + (kind == .clip ? 0 : -4)
            item.attach = CollageItems.attachment(of: item, to: anchor, canvas: canvas)
        } else if kind.isTape, !isFreeform, let path = selection,
                  let frame = geometry.frames.first(where: { $0.path == path }), frame.cell.kind == .photo {
            let r = frame.rect.cgRect
            item.cx = Double(r.midX) / Double(canvas.width)
            item.cy = Double(r.minY) / Double(canvas.height)
        } else if kind == .barcode {
            // 条码放右下角（封面惯例：离边约 4% 短边），离的是版心（页边距 / 四边边距以内）的边：零边距封面上
            // 版心就是成品，照旧离成品边 4%；有页边距的版式上条码整块落在照片里，不会冲出照片右下角几像素。
            let w = Double(canvas.width)
            let h = Double(canvas.height)
            let content = CollageLayout.contentRect(canvas: canvas, style: project.style)
            let inset: Double = 0.04 * short
            let halfW: Double = item.width * short / 2
            let halfH: Double = item.height * short / 2
            let right: Double = Double(content.x1) - inset - halfW
            let bottom: Double = Double(content.y1) - inset - halfH
            item.cx = min(1, max(0, right / w))
            item.cy = min(1, max(0, bottom / h))
        } else {
            item.cx = canvas.seams == .fold ? 0.75 : 0.5
            item.cy = kind.isTape ? 0.12 : 0.5
        }
        mutateItems(createPage: true) { $0.append(item) }
        selectItem(item.id)
    }

    func addItemText() {
        var item = CollageItem(kind: .text)
        item.text = CollageText(lines: [
            CollageTextLine("{title}", font: .hanzipen, weight: .regular, size: 0.05, color: .ink),
        ], vertical: false, alignH: .center, alignV: .center)
        item.width = 0.5
        item.height = 0.1
        // 相册放右半页：正中是中缝。
        item.cx = project.canvas.seams == .fold ? 0.75 : 0.5
        item.cy = 0.88
        item.rotation = -3
        mutateItems(createPage: true) { $0.append(item) }
        selectItem(item.id)
    }

    /// 散落版上放一张相纸：按照片比例做一张相纸，落点即中心（夹回画布里；相册里不压中缝）。
    func addPhotoItem(_ photoID: String, at point: CGPoint) {
        guard let photo = photoMap[photoID] else { return }
        // 拖到画布外的留白里松手：照片不能放到画布外面去（看不见、以为没放上）。
        let p = CGPoint(x: min(0.92, max(0.08, point.x)), y: min(0.92, max(0.08, point.y)))
        // 已经在这一页上的同一张：挪过去（大小、角度不变，连同贴在上面的胶带提到最上面），不重复放。
        if let existing = page?.items.first(where: { $0.kind == .photo && $0.photoID == photoID }) {
            var target = existing
            target.cx = Double(p.x)
            target.cy = Double(p.y)
            target = clearOfFold(target)
            mutateItems { items in
                let group = CollageItems.group(of: existing.id, in: items)
                guard !group.isEmpty else { return }
                let set = Set(group)
                let block = group.map { items[$0].id == existing.id ? target : items[$0] }
                items = items.enumerated().filter { !set.contains($0.offset) }.map(\.element) + block
            }
            selectItem(existing.id)
            return
        }
        let item = clearOfFold(Self.photoItem(photo, frame: page?.scatter?.frame ?? .polaroid, at: p))
        mutateItems(createPage: true) { $0.append(item) }
        selectItem(item.id)
    }

    /// 相册跨页：相纸横在中缝上就挪到它中心所在的那一侧（书脊会吃掉中间一条）。
    private func clearOfFold(_ item: CollageItem) -> CollageItem {
        let canvas = project.canvas
        guard canvas.seams == .fold else { return item }
        let b = CollageItems.bounds(item, canvas: canvas)
        let w = Double(canvas.width)
        let band: Double = canvas.foldBand
        guard Double(b.minX) < w / 2 + band, Double(b.maxX) > w / 2 - band else { return item }
        let half = Double(b.width) / 2
        let x: Double = item.cx < 0.5 ? (w / 2 - band - half) : (w / 2 + band + half)
        var out = item
        out.cx = min(1, max(0, x / w))
        return out
    }

    /// 按照片比例做一张相纸（约占画布一成三面积），落点即中心，稍微斜一点。
    static func photoItem(_ photo: CollagePhotoRef, frame: CollageItemFrame, at point: CGPoint) -> CollageItem {
        var item = CollageItem(kind: .photo)
        item.photoID = photo.id
        item.frame = frame
        let outer = CollageItems.outerAspect(inner: min(1.45, max(0.72, photo.aspect)), frame: frame)
        let area = 0.13
        item.width = (area * outer).squareRoot()
        item.height = item.width / outer
        item.cx = Double(point.x)
        item.cy = Double(point.y)
        item.rotation = Double(Int.random(in: -6...6))
        item.shadow = 0.55
        return item
    }

    /// 删相纸时贴在它上面的胶带一起删（mutateItems 里按相纸还在不在收拾）。
    func deleteItem(_ id: UUID) {
        mutateItems { $0.removeAll { $0.id == id } }
        if selectedItem == id { selectedItem = nil }
    }

    func duplicateItem(_ id: UUID) {
        guard let item = page?.items.first(where: { $0.id == id }) else { return }
        var copy = item
        copy.id = UUID()
        copy.cx += 0.03
        copy.cy += 0.03
        // 复制出来的是用户自己的：不算自动撒的（换一批不换它），也不是哪个文字格转来的。
        copy.generated = false
        copy.sourceCell = nil
        // moved：复制出来的贴纸按新位置记它贴在哪张相纸上（不然会被按原来的位置摆回去叠在一起）。
        mutateItems(moved: copy.id) { $0.append(copy) }
        selectItem(copy.id)
    }

    /// 置顶 / 置底：相纸连同贴在上面的胶带一起挪（胶带要一直在它那张的上面一层）。
    func moveItemInStack(_ id: UUID, toFront: Bool) {
        mutateItems { items in
            let group = CollageItems.group(of: id, in: items)
            guard !group.isEmpty else { return }
            let set = Set(group)
            let block = group.map { items[$0] }
            let rest = items.enumerated().filter { !set.contains($0.offset) }.map(\.element)
            items = toFront ? rest + block : block + rest
        }
    }

    /// 在选中格子的某一边加一个文字格（没选中就加在整版下方）。
    func addTextCell(edge: CollageLayout.Edge, vertical: Bool) {
        // 散落版不画切分树：文字格加进去看不见。散落版用手写字。
        guard !isFreeform else {
            addItemText()
            return
        }
        let text = vertical ? CollageTemplates.verticalTitle(size: 0.06, seal: "光", date: true)
                            : CollageTemplates.centeredTitle()
        let target = selection ?? []
        let canvas = editCanvas
        mutateRoot { root in
            guard target.isEmpty else { return CollageLayout.insert(.text(text), at: target, edge: edge, into: root) }
            // 相册跨页：字只加在一页上（上、下横排加在右页，竖排加在那一边的那一页）—— 整个跨页加一条，
            // 居中的标题正好压在书脊上。
            if canvas.seams == .fold, let fold = CollageLayout.foldPath(root) {
                var out = root
                out.update(at: fold + [edge == .left ? 0 : 1]) { page in
                    page = Self.textBand(text, edge: edge, around: page, verticalShare: 0.3)
                }
                return out
            }
            return Self.textBand(text, edge: edge, around: root, verticalShare: 0.22)
        }
    }

    /// 在一棵子树的一边加一条文字：横排占一成四高，竖排占 verticalShare 宽。
    private static func textBand(_ text: CollageText, edge: CollageLayout.Edge, around node: CollageNode,
                                 verticalShare: Double) -> CollageNode {
        let axis: CollageAxis = (edge == .left || edge == .right) ? .row : .column
        let newFirst = edge == .left || edge == .top
        let leaf = CollageNode.leaf(.text(text))
        let share = axis == .row ? verticalShare : 0.14
        return newFirst ? .split(axis, share, leaf, node) : .split(axis, 1 - share, node, leaf)
    }

    /// `coalesce`：滑杆、取色器连续拖动合成一步；点色块、选预设、切开关每次一步。`key`：哪一根滑杆（样式里的那一项，
    /// 见 pushUndo）—— 两根滑杆连着拖记两步。
    /// `filmDefaults`：换进光谱色调时带上这一款的颗粒 / 晕光起始值（CollageFilmEffects.adoptDefaults）；
    /// 调用方自己明说了颗粒晕光（AI 给了 film_grain / film_halation）时传 false。
    func setStyle(_ style: CollageStyle, coalesce: Bool = true, key: AnyHashable? = nil, filmDefaults: Bool = true) {
        // 婚礼 fine-art 的边距按这本册子算（预设里是 30×30 的数）；别的样式、自己改过边距的原样。
        var style = CollageStyleFineArt.adapted(style, to: project.canvas) ?? style
        if filmDefaults {
            var next = project
            next.style = style
            CollageFilmEffects.adoptDefaults(before: project, into: &next, look: style.look)
            style = next.style
        }
        guard style != project.style else { return }
        pushUndo(coalesce: coalesce, key: key)
        project.style = style
        // 下次新建拼图沿用：只在你改过之后才记（以前退出时把出厂值写回 state.json）。fine-art 的边距按新建时的画布记
        // （单张画布 = 预设本来的数），不把这本册子重算过的带到下一张拼图上。
        defaultStyle = CollageStyleFineArt.adapted(style, from: project.canvas, to: defaultCanvas) ?? style
        scheduleStateSave()
        commitEdit()
    }

    /// `coalesce`：出血/安全区滑杆拖一下几十个值，只记一次撤销。`key`：合的是哪一项（同 pushUndo）：先改页数再切色彩是两步。
    func setCanvas(_ canvas: CollageCanvas, coalesce: Bool = false, key: AnyHashable? = nil) {
        guard canvas != project.canvas else { return }
        // 还在算的「换一批」是按旧画布算的：落到新画布上会出画、压切缝。
        cancelSolveIfRunning()
        pushUndo(coalesce: coalesce, key: key)
        let old = project.canvas
        project.canvas = canvas
        // 婚礼 fine-art：边距跟着册子尺寸重算，排好的页上的小字不小于 2.8mm（别的样式原样）。
        if let adapted = CollageStyleFineArt.adapted(project.style, from: old, to: canvas) {
            project.style = adapted
            project.pages = CollageStyleFineArt.readable(project.pages, on: canvas)
        }
        refitFreeformPages(from: old)
        if !isAlbum {
            defaultCanvas = canvas
            scheduleStateSave()
        }
        clearAlternatives()
        commitEdit()
        if abs(old.aspect - canvas.aspect) > 0.001, isFreeform {
            setNotice("散落版按新画布等比缩放了；想按新比例重新撒点「换一批」")
        }
    }

    /// 相册装订方式。换成胶装：整版铺满两页的单张改成「左页日期 + 右页大图」（同一步撤销），散落页的相纸
    /// 挪出更宽的中缝带；别的跨页里还压着中缝的照片报出来，让人点「换一批」。
    func setBinding(_ binding: CollageBinding) {
        guard project.canvas.seams == .fold, binding != project.canvas.binding else { return }
        // 换装订会改跨页（整版改单页大图、散落页让中缝）：先退出封面编辑，停在封面上看不到（审查发现）。
        setEditingCover(false)
        cancelSolveIfRunning()
        pushUndo()
        let oldBinding = project.canvas.binding
        project.canvas.binding = binding
        // 封面估书脊用的每张纸厚跟着装订走：还是旧装订的默认值（没手改过）就换成新装订的默认值，手改过的不动。
        // 同一步撤销（R2#5：以前做封面时按当时的装订定死，之后换装订、套规格都不跟）。
        if let sheet = project.bookCover?.sheetMM, sheet == CollageBookCover.defaultSheetMM(oldBinding) {
            project.bookCover?.sheetMM = CollageBookCover.defaultSheetMM(binding)
        }
        var fixed = 0
        if binding == .glued {
            let ctx = spreadContext   // 已经是新的装订方式：CollageAlbum.layout 不会再给整版跨页
            let map = photoMap
            for i in project.pages.indices {
                if project.pages[i].freeform {
                    project.pages[i].items = CollageScatter.clearOfFold(project.pages[i].items, canvas: project.canvas)
                    continue
                }
                let root = project.pages[i].root
                guard root.isLeaf, let cell = root.cell, cell.kind == .photo,
                      let id = cell.photoID, let photo = map[id] else { continue }
                var solo = CollageAlbum.layout(CollageAlbum.Spread(kind: .solo, photos: [photo]),
                                               previousSignature: "", context: ctx, seed: UInt64(i + 1))
                // 照片上压的字（全部字块）跟着照片走。
                if !cell.overlays.isEmpty,
                   let p = solo.leafPaths().first(where: { solo.node(at: $0)?.cell?.photoID == id }) {
                    solo.update(at: p) { $0.cell?.overlays = cell.overlays }
                }
                project.pages[i].root = solo
                fixed += 1
            }
        }
        clearAlternatives()
        selection = nil
        commitEdit()
        let crossing = crossFoldPages()
        var text = binding == .glued ? "胶装：照片不跨中缝，中缝两侧各留 12mm" : "平铺对裱：横图可以铺满两页"
        if fixed > 0 { text += "；\(fixed) 个整版跨页改成了单页大图" }
        if binding == .glued, !crossing.isEmpty {
            text += "；第 " + crossing.map { "\($0 + 1)" }.joined(separator: "、") + " 页还有照片压在中缝上，点「换一批」重排"
        }
        setNotice(text)
    }

    // MARK: - 水印（工程自带的快照，全部可撤销）

    /// 水印每改一次 +1（编辑、撤销 / 重做、换工程都算）；交接开始时也占一个号。交接的照片读完时号变了
    /// （又来了一次交接、或者等的时候在检视器里改过水印），旧请求就不再盖上去。
    private(set) var watermarkRevision = 0
    /// 最近一次交接占的号（号对不上时分得清是被新的交接取代了，还是手动改过）。
    private(set) var latestHandoffRevision = 0

    /// 交接占的号，连同占之前的两个号：这次交接一张都没带进来，就把号还回去（releaseWatermarkRevision）。
    struct WatermarkTicket {
        let revision: Int
        fileprivate let before: Int
        fileprivate let latestBefore: Int
    }

    func reserveWatermarkRevision() -> WatermarkTicket {
        let ticket = WatermarkTicket(revision: watermarkRevision + 1, before: watermarkRevision,
                                     latestBefore: latestHandoffRevision)
        watermarkRevision = ticket.revision
        latestHandoffRevision = ticket.revision
        return ticket
    }

    /// 交接一张照片都没带进来（都读不了）：它什么都没套，不能算「后面又来了一次交接」—— 号还回去，还在等照片
    /// 的上一次交接照常套水印。占号之后水印又改过、又来了交接（号已经不是它的了）就不动。
    func releaseWatermarkRevision(_ ticket: WatermarkTicket) {
        guard watermarkRevision == ticket.revision else { return }
        watermarkRevision = ticket.before
        latestHandoffRevision = ticket.latestBefore
    }

    /// 关掉一层 / 一层的文字时记下原来的设置（只在这次打开期间、只对当前工程，不存盘）：再打开时恢复，
    /// 不是变回默认值。
    private var stashedMarkLayers: [CollageMarkLayerKind: CollageMarkLayer] = [:]
    private var stashedMarkTexts: [CollageMarkLayerKind: CollageMarkText] = [:]

    /// `coalesce`：滑杆连续拖动合成一步；开关、换位置每次一步。水印跟着工程走，不记成下次新建的默认。
    func setWatermark(_ wm: CollageWatermark?, coalesce: Bool = false) {
        guard wm != project.watermark else { return }
        pushUndo(coalesce: coalesce)
        project.watermark = wm
        watermarkRevision += 1
        commitEdit()
    }

    /// 开 / 关一层（检视器的开关、命令行 wmlayer 都走这里）。关：整层拿掉，设置记下来；开：有记着的就原样
    /// 恢复，没有就用默认值 —— 工程里还没签名时先开着文字（开了马上看得见）。
    func setMarkLayer(_ kind: CollageMarkLayerKind, on: Bool) {
        guard on else {
            guard let layer = project.watermark?.layer(kind) else { return }
            stashedMarkLayers[kind] = layer
            updateWatermark { $0.setLayer(kind, nil) }
            return
        }
        guard project.watermark?.layer(kind) == nil else { return }
        var layer = CollageMarkLayer()
        // 记着的不删：开了又撤销（= 又关上）再开，还是这一份；下次真关掉时换成那时的设置。
        if let kept = stashedMarkLayers[kind] {
            layer = kept
        } else if project.watermark?.signature == nil {
            layer.text = CollageMarkText()
        }
        updateWatermark { $0.setLayer(kind, layer) }
    }

    /// 开 / 关一层的文字：关的时候记下这段字（自定义的字、字号、位置），再开时恢复。层没开 = 不动。
    func setMarkText(_ kind: CollageMarkLayerKind, on: Bool) {
        guard let layer = project.watermark?.layer(kind), (layer.text != nil) != on else { return }
        if let text = layer.text { stashedMarkTexts[kind] = text }
        let text = on ? (stashedMarkTexts[kind] ?? CollageMarkText()) : nil
        updateWatermark { wm in
            guard var l = wm.layer(kind) else { return }
            l.text = text
            wm.setLayer(kind, l)
        }
    }

    /// 改水印的某几样；还没加过水印就从默认值起。
    func updateWatermark(coalesce: Bool = false, _ body: (inout CollageWatermark) -> Void) {
        var wm = project.watermark ?? CollageWatermark()
        body(&wm)
        setWatermark(wm, coalesce: coalesce)
    }

    /// 签名图拷一份进 <dataDir>/collage/assets/<sha1>.png（原文件挪走、改名也不影响已存的拼图）。
    /// 解不成图的不收；同一张图只存一份。
    func importSignature(from url: URL) -> CollageSignature? {
        guard let data = try? Data(contentsOf: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else {
            setNotice("签名图读不了：\(url.lastPathComponent)")
            return nil
        }
        let key = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let dir = stateDir.appendingPathComponent("assets")
        let dest = dir.appendingPathComponent("\(key).png")
        if !FileManager.default.fileExists(atPath: dest.path) {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try data.write(to: dest, options: .atomic)
            } catch {
                lastError = "签名图存不进拼图资料: \(error.localizedDescription)"
                return nil
            }
        }
        return CollageSignature(file: dest.path, key: key, sourceName: url.lastPathComponent)
    }

    /// 水印页的设置套进拼图的一层（一步撤销）：换算成比例、签名拷一份进来。签名开关跟水印页看到的
    /// 一致：水印页没签名（或读不了）这一层就不画签名，不会冒出工程里以前那张。相框、画布比例会改画布
    /// 尺寸，不带进来，开着就提示一句。既没签名也没字：提示，什么都不改。
    /// 返回套没套上。专门套了水印就是要它出现在导出里：这个拼图以前关掉的「导出带水印」重新打开（说一声）。
    @discardableResult
    func adoptWatermark(config: WatermarkEngine.Config, signatureURL: URL?, layer kind: CollageMarkLayerKind,
                        refShort: Double, presetName: String?) -> Bool {
        var layer = CollageMarkLayer(config: config, refShort: refShort)
        layer.presetName = presetName
        let signature = config.signatureEnabled ? signatureURL.flatMap { importSignature(from: $0) } : nil
        layer.signatureOn = signature != nil
        guard layer.hasContent(signature: signature != nil) else {
            setNotice(signatureURL != nil && config.signatureEnabled
                      ? "签名图读不了，水印页也没开文字：拼图的水印没改"
                      : "水印页没有签名也没有文字：没什么可带进拼图")
            return false
        }
        let exportWasOff = project.watermark?.exportEnabled == false
        updateWatermark { wm in
            wm.setLayer(kind, layer)
            if let signature { wm.signature = signature }
            wm.exportEnabled = true
        }
        // 套进来的设置取代了这一层关掉时记着的那份。
        stashedMarkLayers[kind] = nil
        stashedMarkTexts[kind] = nil
        var notes: [String] = []
        if config.signatureEnabled, signatureURL != nil, signature == nil { notes.append("签名图读不了，只带了文字") }
        if config.frame.enabled || config.canvasRatio.enabled {
            notes.append("相框 / 画布比例没有带进拼图（只在水印页单张导出时生效）")
        }
        if exportWasOff { notes.append("这个拼图的「导出带水印」重新打开了") }
        if !notes.isEmpty { setNotice(notes.joined(separator: "；")) }
        return true
    }

    // MARK: - 印刷放大

    /// 一张照片在成品上要放大多少。
    struct UpscaleIssue: Hashable {
        var page: Int
        var photoID: String
        var factor: Double
    }

    /// 超过这个倍数印出来会软（SmartAlbums 默认也是 120%；建议别过 150%、绝不过 200%）。
    nonisolated static let upscaleLimit = 1.2

    /// 当前页这一格的放大倍数（和渲染器同一个取景、同一块画出来的区域，成品像素）。waitForMask 同 window(for:)。
    func upscale(for frame: CollageLayout.Frame, waitForMask: Bool = true) -> Double? {
        guard frame.cell.kind == .photo, let id = frame.cell.photoID, let photo = photoMap[id],
              let window = window(for: frame, waitForMask: waitForMask) else { return nil }
        let drawn = CollageCrop.drawnRect(window: window, photo: photo, cell: frame.cell, in: photoArea(for: frame))
        return CollageCrop.upscale(photo: photo, window: window, drawn: drawn)
    }

    /// 画布叠加层每一格的角标（没有角标的格子不在里面），按页、选中、路人信息和蒙版的版本缓存，工程一改就作废：
    /// 悬停到缝上、拖照片经过画布时叠加层重算，不再每一格重新取景。
    /// 放大倍数：GUI 里不在主线程等蒙版（没算好先按普通取景给，算好 masksVersion 一变就重算）；命令行照旧等，
    /// 快照逐字节可比。
    func canvasBadges() -> [[Int]: CollageCanvasBadge] {
        let key = BadgeKey(page: pageIndex, selection: selection, hintsVersion: hintsVersion, masksVersion: masksVersion)
        // 蒙版不一定等预热那一批算完才有（预览渲染、检视器也会顺手算）：按普通取景算过的那几张有了蒙版就重算。
        if let cached = derived.badges, cached.key == key, !cached.waiting.contains(where: CollageMasks.isSettled) {
            return cached.value
        }
        derived.overflowItems = textItemOverflows()
        var out: [[Int]: CollageCanvasBadge] = [:]
        var waiting: [CollagePhotoRef] = []
        let isPrint = project.canvas.isPrint
        let map = photoMap
        for frame in geometry.frames {
            if CollageCover.applies(to: frame.cell), let id = frame.cell.photoID, let photo = map[id],
               !CollageMasks.isSettled(photo) {
                waiting.append(photo)
            }
            let window = window(for: frame, waitForMask: false)
            var badge = CollageCanvasBadge()
            badge.locked = frame.cell.locked
            badge.cutsFace = window?.cutsFace ?? false
            // 路人只在选中的那一格标（景区照片几乎格格有路人，以前满屏橙色角标）；切脸一直标。
            badge.bystander = (window?.hitsBystander ?? false) && selection == frame.path
            // 印刷画布：放大超过 120% 的格子一直标（印出来会软）。
            if isPrint, let up = upscale(for: frame, waitForMask: AppRuntime.headless), up > Self.upscaleLimit {
                badge.upscale = up
            }
            badge.textOverflow = bodyOverflows(frame)
            if !badge.isEmpty { out[frame.path] = badge }
        }
        derived.badges = (key, out, waiting)
        return out
    }

    /// 正文放不下的文字图层（画布上标角标）；先调 canvasBadges() 再取。
    var overflowingItems: Set<UUID> { derived.overflowItems }

    /// 这一页占位符的值（和渲染器同一套：页级色调换进样式）。
    private func pageTextVariables(_ page: CollagePage) -> [String: String] {
        CollageTypeset.variables(project: CollageLooks.project(project, page: page), root: page.root, photos: photoMap,
                                 pagePhotoIDs: page.photoIDs, pageID: page.id)
    }

    /// 这一格的正文放不下（导出前检查拦的同一件事）：文字格、照片上压的字。
    private func bodyOverflows(_ frame: CollageLayout.Frame) -> Bool {
        let cell = frame.cell
        guard let page else { return false }
        if cell.kind == .text, let text = cell.text, text.body != nil {
            let canvas = project.canvas
            let trim = CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height)
            let safe = CGFloat(canvas.safe)
            let rect = frame.rect.cgRect
            let area = safe > 0 ? CollageRender.insetFromTrim(rect, trim: trim, by: safe) : rect
            return CollageTypeset.bodyOverflows(text, in: area, short: canvas.shortSide, vars: pageTextVariables(page))
        }
        guard cell.overlays.contains(where: { $0.text.body != nil }) else { return false }
        let vars = overlayVariables(at: frame.path)
        return overlayPlacements(for: frame).compactMap { $0 }.contains {
            CollageTypeset.bodyOverflows($0.text, in: $0.rect, short: $0.short, vars: vars, fitted: true)
        }
    }

    private func textItemOverflows() -> Set<UUID> {
        guard let page else { return [] }
        let texts = items.filter { $0.kind == .text && $0.text?.body != nil }
        guard !texts.isEmpty else { return [] }
        let canvas = project.canvas
        let vars = pageTextVariables(page)
        return Set(texts.filter { item in
            guard let text = item.text else { return false }
            return CollageTypeset.bodyOverflows(text, in: CollageItems.localRect(item, canvas: canvas),
                                                short: canvas.shortSide, vars: vars)
        }.map(\.id))
    }

    /// 全部页里放大超过 limit 的照片（网格格子 + 散落相纸），倍数大的在前。
    func upscaleIssues(limit: Double = CollageStore.upscaleLimit) -> [UpscaleIssue] {
        Self.upscaleIssues(project: project, hints: hints, limit: limit)
    }

    /// 每张照片画在哪、取景是什么（封面取景、人物挡字的格子按 CollageCover 的决定）在 CollagePreflight.placements：
    /// 导出前检查（放大、脸压中缝、贴边没铺出血）和这里共用一套。
    static func upscaleIssues(project: CollageProject, hints: [String: CollageCrop.Hints],
                              limit: Double = upscaleLimit) -> [UpscaleIssue] {
        var out: [UpscaleIssue] = []
        for p in CollagePreflight.placements(project: project, hints: hints) {
            let k = CollageCrop.upscale(photo: p.photo, window: p.window, drawn: p.drawn)
            if k > limit { out.append(UpscaleIssue(page: p.page, photoID: p.photo.id, factor: k)) }
        }
        return out.sorted { $0.factor > $1.factor }
    }

    /// 有照片压在中缝上的跨页（页号从 0 起）：网格页看照片实际画的区域（完整显示按画出来的那块），
    /// 散落页看相纸外框。
    func crossFoldPages() -> [Int] {
        var out: [Int] = []
        for use in Self.crossFoldUses(project: project) where out.last != use.page { out.append(use.page) }
        return out
    }

    /// 压在中缝上的一张照片：哪一页、哪一格（网格页）或哪个图层（散落页的相纸）。
    struct CrossFoldUse: Hashable {
        var page: Int
        var path: [Int]?
        var item: UUID?
        var photoID: String
    }

    /// 全部页里压在中缝上的照片（按页、阅读顺序）。检视器橙字、换装订时的提示（crossFoldPages）和导出前检查的
    /// 「照片跨中缝」（优化分析 A3，胶装才报）共用这一个判断。
    nonisolated static func crossFoldUses(project: CollageProject) -> [CrossFoldUse] {
        let canvas = project.canvas
        guard canvas.seams == .fold else { return [] }
        let mid = CGFloat(canvas.width) / 2
        var map: [String: CollagePhotoRef] = [:]
        for p in project.photos where map[p.id] == nil { map[p.id] = p }
        func crosses(_ r: CGRect) -> Bool { r.minX < mid - 1 && r.maxX > mid + 1 }
        var out: [CrossFoldUse] = []
        for (i, page) in project.pages.enumerated() {
            if page.freeform {
                for it in page.items where it.kind == .photo {
                    guard let id = it.photoID, map[id] != nil, crosses(CollageItems.bounds(it, canvas: canvas)) else { continue }
                    out.append(CrossFoldUse(page: i, path: nil, item: it.id, photoID: id))
                }
                continue
            }
            let frames = CollageLayout.pageGeometry(page.root, canvas: canvas, style: project.style).frames
            for f in frames {
                guard f.cell.kind == .photo, let id = f.cell.photoID, let photo = map[id] else { continue }
                let area = CollageCrop.photoArea(cell: f.cell, rect: f.rect.cgRect, style: project.style)
                let drawn = f.cell.contain ? CollageCrop.aspectFit(photo.aspect, in: area) : area
                if crosses(drawn) { out.append(CrossFoldUse(page: i, path: f.path, item: nil, photoID: id)) }
            }
        }
        return out
    }

    /// 画布比例变了：散落页整页等比缩放放进新画布（摆法不变、不会出画）。网格页的切分树本来就按比例缩放。
    private func refitFreeformPages(from old: CollageCanvas) {
        let canvas = project.canvas
        guard abs(old.aspect - canvas.aspect) > 0.001 else { return }
        for i in project.pages.indices where project.pages[i].freeform {
            project.pages[i].items = CollageItems.refit(project.pages[i].items, from: old, to: canvas)
        }
    }

    func setTitle(_ title: String) {
        guard title != project.title else { return }
        pushUndo(coalesce: true)
        project.title = title
        commitEdit()
    }

    func setSubtitle(_ subtitle: String) {
        guard subtitle != project.subtitle else { return }
        pushUndo(coalesce: true)
        project.subtitle = subtitle
        commitEdit()
    }

    /// 刊头（{masthead}）：空 = 按标题生成（见 CollageTypeset.mastheadText）。
    func setMasthead(_ masthead: String) {
        guard masthead != project.masthead else { return }
        pushUndo(coalesce: true)
        project.masthead = masthead
        commitEdit()
    }

    /// 期号（{issue}）：空 = 页码。
    func setIssue(_ issue: String) {
        guard issue != project.issue else { return }
        pushUndo(coalesce: true)
        project.issue = issue
        commitEdit()
    }

    // MARK: - 分层色调

    /// 这一页单独的色调（nil = 跟整个工程）。`key`：同 setStyle（暗房拖这一页的强度）。
    func setPageLook(_ look: CollageLookSetting?, coalesce: Bool = false, key: AnyHashable? = nil) {
        guard project.pages.indices.contains(pageIndex), project.pages[pageIndex].look != look else { return }
        let before = project
        pushUndo(coalesce: coalesce, key: key)
        project.pages[pageIndex].look = look
        // 换进光谱色调：颗粒晕光的起始值记在整组上，和这一下是同一步撤销。
        CollageFilmEffects.adoptDefaults(before: before, into: &project, look: look?.look)
        commitEdit()
    }

    /// 选中格子单独的色调（nil = 跟页面）。只对照片格。`key`：同 setStyle（暗房拖这一格的强度）。
    func setCellLook(_ look: CollageLookSetting?, coalesce: Bool = false, key: AnyHashable? = nil) {
        guard selectedCell?.kind == .photo, selectedCell?.look != look else { return }
        let before = project
        updateSelectedCell(coalesce: coalesce, key: key) { $0.look = look }
        // 同 setPageLook：同一步撤销（快照是 updateSelectedCell 记的，这里接着改不另记）。
        var next = project
        CollageFilmEffects.adoptDefaults(before: before, into: &next, look: look?.look)
        if next.style != project.style {
            project.style = next.style
            commitEdit()
        }
    }

    // MARK: - 相册封面（C1–C4；模型、渲染、ops、文档面板在 CollageBookCover*.swift）

    /// 正在编辑封面：画布上是整张封面，选格子、换照片、改字落在封面那块的切分树上。不动 pageIndex，封面也不进 pages ——
    /// page / root / context / geometry / setRoot / setPage 这几个咽喉按它改指封面，mutateRoot、updateSelectedCell、
    /// updateText、swap、move、removeCell、place 就都落到封面上（place 转给 placeOnCover）。只在相册、有封面时为真：
    /// 工程变了（撤销到没封面、去掉封面、切回单张）、换了跨页（pageIndex）都自动退出。界面用 setEditingCover。
    @Published private(set) var editingCover = false {
        didSet {
            guard editingCover != oldValue else { return }
            finishCropEditForNavigation()
            selection = nil
            selectedItem = nil
            clearAlternatives()
            // 几何、角标都是按「当前页」缓存的：换成封面 / 换回跨页都作废。
            derived = Derived()
            setNeedsRender()
        }
    }

    /// 进 / 出封面编辑（跨页条最前面那张「封面」卡）。不是相册、没做封面进不去。
    func setEditingCover(_ on: Bool) {
        editingCover = on && isAlbum && project.bookCover != nil
    }

    /// 改封面（做、改书脊、换照片、去掉……）：一步撤销（coalesce / key 同 pushUndo：连着敲书脊宽合成一步）。什么都没变不记。
    func updateBookCover(coalesce: Bool = false, key: AnyHashable? = nil, _ body: (inout CollageBookCover?) -> Void) {
        var next = project.bookCover
        body(&next)
        guard next != project.bookCover else { return }
        cancelSolveIfRunning()
        pushUndo(coalesce: coalesce, key: key)
        project.bookCover = next
        commitEdit()
    }

    /// 画布视口（像素）：编辑封面时预览按整张封面放进视口算缩放（CollageBookCoverStore.coverPreviewJob）。
    var previewViewport: CGSize { viewportPixels }

    // MARK: - 印样 / 底片条

    /// 这一页改成印样：托盘照片按拍摄先后排成一卷（spec 给了就按它的规格、排法；没给 = 按照片比例挑规格）。
    /// 页上的贴纸、手写字留着；格子里的压字、文字格不要（印样没有格子）。一步撤销。
    func makeContactSheet(_ spec: CollageContactSheet? = nil) {
        let pool = contactPool
        guard !pool.isEmpty else {
            setNotice(project.photos.isEmpty ? "托盘是空的：先带照片进来" : "托盘里的照片都在别的跨页上了")
            return
        }
        cancelPendingSolve()
        pushUndo()
        var sheet = spec ?? CollageContactSheet(format: CollageContact.suggestedFormat(pool))
        if let old = page?.contactSheet, spec == nil { sheet = old }
        // 新建的印样（这一页原来不是印样）落在偏深的底色上：换成白相纸（黑场压在深色上分不出来）。
        // 底片条放在什么底上都行，照用页面底色；已经是印样的「按托盘重排」不动纸。
        if page?.contactSheet == nil, sheet.layout == .sheet, sheet.paper == nil, let current = page {
            let projected = CollageLooks.project(project, page: current)
            let bg = CollageRender.backgroundColor(project: projected, pagePhotoIDs: current.photoIDs, photos: photoMap)
            if !CollageContact.suitsSheet(bg) { sheet.paper = CollageContact.defaultPaper(.sheet) }
        }
        var newPage = CollageContact.page(photos: pool, spec: sheet)
        if let old = page {
            newPage.id = old.id
            newPage.look = old.look
            // 散落版的相纸（和贴在相纸上的胶带）是那一版的照片，不带过来。
            newPage.items = old.freeform ? old.items.filter { $0.kind != .photo && $0.attach == nil } : old.items
        }
        setPage(newPage)
        clearAlternatives()
        selection = nil
        commitEdit()
        let n = newPage.contactSheet?.frames.count ?? 0
        let dropped = pool.count - n
        // 底片条模板（choice = best）托盘比格子多时是每场挑一张（同检视器的帧数那一行）。
        let picked = newPage.contactSheet?.choice == .best && dropped > 0
        let order = picked ? "每场挑最好的一张、按拍摄先后排" : "按拍摄先后排"
        setNotice("印样：\(n) 帧\(order)" + (dropped > 0 ? "（这一页放不下的 \(dropped) 张没上）" : ""))
    }

    /// 印样换白相纸（检视器「印样」框在深色纸上提示）：只换这一页印样自己的纸（contactSheet.paper），
    /// 工程的底色、相册里别的页不动；一步撤销。
    func useWhitePaper() {
        updateContactSheet { $0.paper = CollageContact.defaultPaper(.sheet) }
    }

    /// 印样能用的照片：托盘全部（相册里别的跨页用了的不拿，同一张不出现在两个跨页上）。
    private var contactPool: [CollagePhotoRef] {
        guard isAlbum else { return project.photos }
        let here = Set(page?.photoIDs ?? [])
        let used = usedPhotoIDs.subtracting(here)
        return project.photos.filter { !used.contains($0.id) }
    }

    /// 改印样的设置（规格、排法、记号、片边字……）。coalesce：拖滑杆、打字连成一步撤销。
    func updateContactSheet(coalesce: Bool = false, _ body: (inout CollageContactSheet) -> Void) {
        guard project.pages.indices.contains(pageIndex), var sheet = project.pages[pageIndex].contactSheet else { return }
        let before = sheet
        body(&sheet)
        refillContactFrames(&sheet, from: before)
        guard sheet != project.pages[pageIndex].contactSheet else { return }
        pushUndo(coalesce: coalesce)
        project.pages[pageIndex].contactSheet = sheet
        commitEdit()
        // 容量变小（换成 120、改少了条数……）：放不下的帧照常记着（改回来还在），说一声没上的有几张。
        let left = max(0, sheet.frames.count - sheet.frameLimit)
        if left > max(0, before.frames.count - before.frameLimit) {
            setNotice("印样：这一页放得下 \(sheet.frameLimit) 帧，后面 \(left) 张没上")
        }
    }

    /// 容量变大（换规格、改每条帧数、条数，或者改成自动）而这一卷还是「托盘按拍摄先后的前 N 张」（帧没手动改过）
    /// 时，按新容量从托盘补齐：不然 6×6 模板建的 12 帧，换成 135 7×5 还是 12 帧，得再点一次「按托盘重排」。
    /// 这一步本身在改帧（拖进来一张、contactframes）、帧动过、容量变小，都不动帧（变小时放不下的照常记成放不下）。
    private func refillContactFrames(_ sheet: inout CollageContactSheet, from before: CollageContactSheet) {
        guard sheet.frames == before.frames else { return }
        let oldCapacity = before.frameLimit
        let newCapacity = sheet.frameLimit
        guard newCapacity > oldCapacity else { return }
        let roll = CollageContact.rollOrder(contactPool).map(\.id)
        let n = sheet.frames.count
        guard n < roll.count, Array(roll.prefix(n)) == sheet.frames else { return }
        sheet.frames = Array(roll.prefix(newCapacity))
    }

    /// 托盘里的一张拖进印样：接在这一卷最后（已经在卷里的不动）。一卷满了（frameLimit）不接：接上也画不出来。
    func addContactFrame(_ photoID: String) {
        if let sheet = page?.contactSheet, !sheet.frames.contains(photoID), sheet.frames.count >= sheet.frameLimit {
            setNotice("印样满了（这一页 \(sheet.frameLimit) 帧）：在「印样」里加条数、每条帧数再拖")
            return
        }
        updateContactSheet { sheet in
            guard !sheet.frames.contains(photoID) else { return }
            sheet.frames.append(photoID)
        }
    }

    /// 印样改回网格：这一卷的精选（没有就前几帧，最多 9 张）排一版；贴纸、手写字留着。
    func leaveContactSheet() {
        guard let sheet = page?.contactSheet else { return }
        let map = photoMap
        // 画得出来的那几帧（放不下的不算，同 CollagePage.photoIDs）。
        let frames = sheet.frames.prefix(sheet.frameLimit).filter { map[$0] != nil }
        let picks = frames.filter { map[$0]?.verdict == .pick || (map[$0]?.verdict == nil && map[$0]?.isPick == true) }
        let ids = Array((picks.isEmpty ? frames : picks).prefix(9))
        guard !ids.isEmpty else {
            pushUndo()
            if project.pages.indices.contains(pageIndex) { project.pages[pageIndex].contactSheet = nil }
            commitEdit()
            return
        }
        // solve 落下来时整页换成新的切分树（pageFor 不带 contactSheet），这一步就是撤销点。
        solve(photoIDs: ids)
    }

    // MARK: - 相册

    // MARK: 整本相册换掉之前先存一份（优化分析第二轮 7）

    private enum KeptAlbum {
        case none
        case saved(String)
        case full
    }

    /// 要把多于一个跨页的相册换掉（切回单张、出一期、按卷出印样）：先存成一个方案（现在这一版已经是某个方案就不用再存）。
    private func keepAlbumBeforeReplacing() -> KeptAlbum {
        guard isAlbum, project.pages.count > 1 else { return .none }
        if let id = currentVariantID, let same = project.variants.first(where: { $0.id == id }) { return .saved(same.name) }
        let base = "相册 \(project.pages.count) 跨页"
        let taken = Set(project.variants.map(\.name))
        let name = (2...).lazy.map { "\(base)（\($0)）" }.first { !taken.contains($0) } ?? base
        switch saveVariant(name: taken.contains(base) ? name : base) {
        case .saved(let variant), .same(let variant): return .saved(variant.name)
        case .full: return .full
        case .empty, .solving: return .none
        }
    }

    /// 换掉整本以后的那半句提示；nil = 没什么可说。
    private func keptAlbumNote(_ kept: KeptAlbum, spreads: Int) -> String? {
        switch kept {
        case .none: return nil
        case .saved(let name): return "整本相册（\(spreads) 个跨页）在方案「\(name)」里，方案栏点它切回来"
        case .full: return "方案满了（\(Self.maxVariants) 个），整本相册没存成方案：要找回来按 ⌘Z"
        }
    }

    /// 方案满了、又要换掉多于一个跨页的相册时界面先问的那句话；nil = 不用问。命令行、MCP 不问（照样能撤销）。
    var albumReplaceConfirmation: String? {
        guard isAlbum, project.pages.count > 1, currentVariantID == nil, project.variants.count >= Self.maxVariants else {
            return nil
        }
        return "方案已经有 \(Self.maxVariants) 个，存不下这本 \(project.pages.count) 个跨页的相册了。换掉以后只能靠 ⌘Z 找回来"
            + "（关掉 app 就找不回了）；也可以先在方案栏删掉几个再来"
    }

    func setMode(_ mode: CollageMode) {
        guard mode != project.mode else { return }
        cancelPendingSolve()
        let spreads = project.pages.count
        let kept = mode == .single ? keepAlbumBeforeReplacing() : .none
        pushUndo()
        let oldCanvas = project.canvas
        // 相册切回单张：只留当前这个跨页（单张一页一张画布），留了第几个、原来几个 —— 提示一句（整本存成方案了）。
        var trimmed: (kept: Int, of: Int)?
        project.mode = mode
        if mode == .album {
            if project.canvas.seams != .fold {
                // 上次是从哪种册子切出去的就回哪种（印厂规格跟着画布），没记过才用默认的。
                project.canvas = project.albumCanvas.flatMap { $0.seams == .fold ? $0 : nil } ?? CollageCanvas.albums[0]
            }
        } else if project.canvas.seams == .fold {
            project.albumCanvas = project.canvas
            project.canvas = CollageCanvas.social[0]
            if project.pages.count > 1 {
                let kept = min(pageIndex, project.pages.count - 1)
                trimmed = (kept + 1, project.pages.count)
                project.pages = [project.pages[kept]]
            }
            pageIndex = 0
        }
        // 切到相册换了画布：婚礼 fine-art 的边距按册子重算（别的样式原样）。
        project.style = CollageStyleFineArt.adapted(project.style, from: oldCanvas, to: project.canvas) ?? project.style
        refitFreeformPages(from: oldCanvas)
        clearAlternatives()
        selection = nil
        commitEdit()
        // 散落页换到相册跨页（有中缝）或从跨页换回单张：按新画布重新撒一版，和切模式算同一步撤销
        // （等比缩放只是先顶着：单张的摆法缩进跨页正好横在中缝上）。
        if oldCanvas != project.canvas, let page, page.freeform, !page.photoIDs.isEmpty {
            scatter(photoIDs: page.photoIDs, spec: page.scatter ?? CollageScatterSpec(), recordUndo: false)
        }
        if let trimmed {
            // 方案还是那本相册的：别在方案栏上标「改过」，免得拿这张单页把它覆盖了。
            if case .saved = kept { activeVariantID = nil }
            setNotice("切回单张：只留了第 \(trimmed.kept) 个跨页（原来 \(trimmed.of) 个）。"
                      + (keptAlbumNote(kept, spreads: spreads) ?? "别的跨页撤销可以找回"))
        } else if mode == .album, project.pages.count == 1,
                  let album = project.variants.last(where: { $0.project.mode == .album && $0.project.pages.count > 1 }) {
            setNotice("原来那本 \(album.project.pages.count) 个跨页的在方案「\(album.name)」里，点它切回来")
        }
    }

    /// 相册编排主题（之后的「自动编排」按它编）、fine-art 的整章黑白。已经排好的跨页不动。
    func setAlbumTheme(_ theme: CollageAlbumTheme, chapterMono: Bool? = nil) {
        let mono = chapterMono ?? project.albumChapterMono
        guard theme != project.albumTheme || mono != project.albumChapterMono else { return }
        let what = theme != project.albumTheme ? "编排换成「\(theme.label)」" : "整章黑白" + (mono ? "开了" : "关了")
        pushUndo()
        project.albumTheme = theme
        project.albumChapterMono = mono
        commitEdit()
        if !project.pages.isEmpty { setNotice(what + "：点「自动编排」按它重排（已经排好的跨页没动）") }
    }

    /// 目标跨页数、每跨页张数（nil = 自动）。已经排好的跨页不动，下一次「自动编排」按它编。
    /// coalesce：步进器连着点合成一步撤销。
    func setAlbumBudget(_ budget: CollageAlbumBudget?, coalesce: Bool = false) {
        let next = budget?.normalized
        guard next != project.albumBudget else { return }
        pushUndo(coalesce: coalesce)
        project.albumBudget = next
        commitEdit()
        let what = next.map { "目标 " + $0.label } ?? "跨页数改回自动"
        if !project.pages.isEmpty { setNotice(what + "：点「自动编排」按它重排（已经排好的跨页没动）") }
    }

    /// 托盘里的全部照片自动编排成相册（去重可关）。有目标跨页数（project.albumBudget）就往那么多个跨页里塞，不删片。
    /// 锁住的跨页（S5）原样留着：上面的照片不参与编排，目标跨页数减掉锁住的个数，编完按锁住页最早一张的拍摄时间插回去
    /// （CollageAlbum.mergeLocked）。界面先问一句（arrangeConfirmation）；命令行、--collage-ui、MCP 直接调这里，不问。
    func autoArrangeAlbum(dedupe: Bool) {
        guard !project.photos.isEmpty else {
            setNotice("托盘是空的：先带精选进来")
            return
        }
        // 整本级的操作先退出封面编辑（审查发现）：排的是跨页，停在封面上看不到结果；落地时 pageIndex = 0，本来就在
        // 第一个跨页上时 didSet 不触发，不会自己退出。
        setEditingCover(false)
        let locked = CollageAlbum.lockedSpreads(project)
        let photos = project.photos.filter { !locked.photoIDs.contains($0.id) }
        let map = photoMap
        let ctx = spreadContext
        // 编排主题跟着工程（「整本婚礼相册」之后再点自动编排还是 fine-art 的规则）。
        let theme = project.albumTheme
        let chapterMono = project.albumChapterMono
        let title = project.title
        let target = project.albumBudget
        let budget = CollageAlbum.budget(target, excludingLocked: locked.pages.count)
        // 锁住的第一个跨页就是扉页：不再出一个（R1#3）。
        let opener = !CollageAlbum.lockedOpener(project)
        busyText = "编排相册…"
        // 编排也在作废机制里：编排期间切回单张、撤销、套模板，结果回来不能盖掉。
        let ticket = beginSolve()
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> ([CollagePage], [CollagePhotoRef], String?, String?) in
                let plan = CollageAlbum.plan(photos, dedupe: dedupe, theme: theme, chapterMono: chapterMono, title: title,
                                             budget: budget, opener: opener)
                // fine-art：拿掉的分开说（同一场只留精选一直开着，「相似只留一张」只管画面相似的）。
                let note = theme == .fineArt && !plan.dropped.isEmpty ? CollageStyleFineArt.droppedNote(photos, plan: plan) : nil
                let pages = CollageAlbum.mergeLocked(CollageAlbum.build(plan, context: ctx, seed: 11), locked: locked.pages,
                                                     photos: map, freshOpener: opener)
                var tail: [String] = []
                // 和目标比的是整本（锁住的也算在里面）。
                let placed = pages.reduce(0) { $0 + $1.photoIDs.count }
                if let outcome = CollageAlbumBudget.outcome(spreads: pages.count, budget: target, photos: placed,
                                                            fineArt: theme == .fineArt) { tail.append(outcome) }
                if let client = CollageAlbum.clientPickNote(photos, plan: plan) { tail.append(client) }
                if !locked.pages.isEmpty { tail.append("锁住的 \(locked.pages.count) 个跨页没动") }
                return (pages, plan.dropped, note, tail.isEmpty ? nil : tail.joined(separator: "；"))
            }.value
            // 编排期间换了场次：结果属于上一个场次，丢掉（不能写进新场次的项目）。
            guard let self, self.sessionToken == ticket.session else { return }
            if self.busyText == "编排相册…" { self.busyText = nil }
            guard ticket.generation == self.solveGeneration, self.isAlbum else { return }
            self.isSolving = false
            self.pushUndo()
            self.project.pages = result.0
            self.albumDropped = result.1
            self.pageIndex = 0
            self.clearAlternatives()
            self.commitEdit()
            let client = result.3.map { "；" + $0 } ?? ""
            if let note = result.2 {
                self.setNotice("编排好 \(result.0.count) 个跨页，\(note) 张（可在托盘里拖回）" + client)
            } else {
                self.setNotice("编排好 \(result.0.count) 个跨页" + (result.1.isEmpty ? "" : "，相似的拿掉 \(result.1.count) 张（可在托盘里拖回）")
                               + client)
            }
        }
    }

    /// F6：「自动编排」（和一键成套「整本婚礼相册」）会替换哪些跨页：相册里已经有跨页、至少一个跨页上有照片时给那句话，
    /// 界面（CollageView 的「自动编排」、左栏「一键成套」）先弹确认；nil = 不用问（还没排过）。store 自己不拦：命令行的
    /// arrange、--collage-ui、MCP 都直接调 autoArrangeAlbum / applyKit，不会被确认框挡住。
    var arrangeConfirmation: String? {
        guard isAlbum, project.pages.contains(where: { !$0.photoIDs.isEmpty }) else { return nil }
        let locked = project.pages.filter(\.locked).count
        return "重排会替换没锁的 \(project.pages.count - locked) 个跨页"
            + (locked > 0 ? "（锁住的 \(locked) 个不动）" : "") + "；⌘Z 能撤回"
    }

    func addPage() {
        pushUndo()
        let blank = CollagePage(root: CollageLayout.blankRoot(for: project.canvas))
        let at = min(project.pages.count, pageIndex + 1)
        project.pages.insert(blank, at: at)
        pageIndex = at
        commitEdit()
    }

    func deletePage(_ index: Int) {
        deletePages(IndexSet(integer: index))
    }

    /// 跨页条右键「往前挪 / 往后挪」：挪一格（S2 的 movePages），画面跟着挪的那一页。
    func movePage(_ index: Int, by delta: Int) {
        let target = index + delta
        guard project.pages.indices.contains(index), project.pages.indices.contains(target), delta != 0 else { return }
        movePages(IndexSet(integer: index), to: delta > 0 ? target + 1 : target)
        pageIndex = target
    }

    /// 选中的照片挪到别的跨页（格式面板「移到上一跨页 / 下一跨页」、右键「移到第…个跨页」）= moveCells。
    func moveSelectedPhoto(toPage target: Int) {
        guard let selection else { return }
        moveCells([selection], toPage: target)
    }

    // MARK: - 相册：跨页操作（相册 A + B · S；界面在第 2 波接，命令行 CollageAlbumEditCLI）

    /// 编辑封面时 page / root / selection 指的是封面那一块（CollageBookCoverStore）：按格子路径动当前跨页的操作（挪到别的
    /// 跨页、换一张、左右页分开换版式）会把封面的路径套到跨页上、或者把别的跨页上的照片换进封面再从那一页拿走。先说一句、返回 true。
    private func refuseWhileEditingCover(_ what: String) -> Bool {
        guard editingCover else { return false }
        setNotice("正在编辑封面：\(what)只对跨页，先点一个跨页")
        return true
    }

    /// F5：这几张里有已经排在相册别的跨页上的（usedOnOtherSpreads，和 MCP 拒绝的同一个判断）：说一句、返回 true。
    /// 单张拼图、全在这一页上的 = false。
    private func refuseOtherSpreads(_ ids: [String]) -> Bool {
        let elsewhere = usedOnOtherSpreads(ids)
        guard let first = elsewhere.first else { return false }
        let at = project.pages.indices.first { $0 != pageIndex && project.pages[$0].photoIDs.contains(first) } ?? pageIndex
        setNotice(Self.otherSpreadNotice(first, page: at, count: elsewhere.count))
        return true
    }

    nonisolated static func otherSpreadNotice(_ id: String, page: Int, count: Int) -> String {
        let move = "要挪过来，右键那一格「移到第…个跨页」"
        guard count > 1 else { return "这张在第 \(page + 1) 个跨页上了：" + move }
        return "\(id) 等 \(count) 张已经在别的跨页上了（\(id) 在第 \(page + 1) 个），没放：" + move
    }

    /// 全空的跨页：没有照片、没有文字格（只有空照片格、留白格；贴纸、手写字不算）。往里放照片 = 按照片重新求解（F1）。
    nonisolated static func isBlankSpread(_ page: CollagePage) -> Bool {
        guard !page.freeform, page.contactSheet == nil, page.photoIDs.isEmpty else { return false }
        return page.root.leaves.allSatisfy { $0.kind != .text }
    }

    /// 一页要重新求解的：照片、文字格；locks 里有锁定格就按它只排其余（solveKeepingLocks），没照片可排时用 fallback；
    /// 压字、单格色调从 carry 那棵树按照片带过来（挪过来的照片带着自己的字）。
    /// S1 的两页 locks 就是同步落下的那棵树（照片插进去 / 拿掉以后收拢的）；F3 的新跨页没有（同步那一步搜一小会儿）。
    private struct PageSolve {
        var photos: [CollagePhotoRef]
        var texts: [CollageCell] = []
        var locks: CollageNode?
        var fallback: CollageNode
        var carry: CollageNode?
        /// 手调的格子比例按哪棵树量（nil = carry 自己）：加照片时是插之前那一页（M-01，见 carryAdjustments 的 aspects）。
        var carryAspects: CollageNode? = nil

        /// F3 新跨页同步那一步搜几次（主线程上）。命令行 landbench 在 photot 上量（2–4 张的跨页）：中位 1 ms 上下，最慢 8 ms
        /// （撞上求解器放宽范围、再搜 2000 次的那一支）；精排还是 16000 次，后台 35–65 ms。插照片、拿照片不搜，0.01 ms。
        static let quickTries = 300

        /// 有锁定格：精排走 solveKeepingLocks 那一支。
        var hasLocks: Bool { locks?.leaves.contains(where: \.locked) == true }

        /// 求解器在这一页上是定的、不用搜：没照片（fallback），或者只有一张、没文字格、没锁（单张那一支，不碰随机数：
        /// 竖图放右页、左页留白，够宽的横图中缝没脸才铺满）。同步那一步就是最后的结果，不用精排。
        var isFixed: Bool { photos.isEmpty || (photos.count == 1 && texts.isEmpty && !hasLocks) }

        func run(_ ctx: CollageLayout.Context, seed: UInt64, tries: Int = 16000) -> CollageNode {
            guard !photos.isEmpty else { return fallback }
            var root: CollageNode
            if hasLocks, let locks {
                root = CollageLayout.solveKeepingLocks(current: locks, context: ctx, tries: 6000, keep: 1, seed: seed)
                    .first?.root ?? locks
            } else {
                root = CollageLayout.solve(CollageLayout.Request(photos: photos, textCells: texts, context: ctx,
                                                                 tries: tries, keep: 1, seed: seed)).first?.root
                    ?? CollageAlbum.fallbackRow(photos, context: ctx)
            }
            if let carry {
                root = CollageLayout.carryOverlays(from: carry, into: root)
                // 这一页其余照片的手调（裁切、景别、完整显示、形状、抠图）按照片 id 带回去（优化分析 A5）。
                root = CollageLayout.carryAdjustments(from: carry, into: root, canvas: ctx.canvas, style: ctx.style,
                                                      aspects: carryAspects)
            }
            return root
        }

        /// 落下的这一版里哪几张的裁切没带过去（格子比例差太多）：挪 / 加照片的提示点名用（CR-01）。没有 carry = 不带手调的页。
        func droppedCrops(in root: CollageNode) -> [String] {
            carry.map { CollageLayout.droppedCrops(from: $0, to: root) } ?? []
        }

        /// 同步落下的那一版（主线程）：定的就是求解结果本身；有现成的树（S1：插进去 / 拿掉以后收拢的，同旧
        /// moveSelectedPhoto）就用它，不搜索；都没有（F3）按 quickTries 搜 —— 和精排同一个种子，精排是同一串随机数接着往后搜。
        func landing(_ ctx: CollageLayout.Context, seed: UInt64) -> CollageNode {
            if isFixed { return run(ctx, seed: seed) }
            if let locks { return locks }
            return run(ctx, seed: seed, tries: Self.quickTries)
        }
    }

    /// 同步落下之后要在后台精排的一页：哪一页（按 id）、怎么排、种子（同以前 solvePages：一次操作 solveSeed 加一，
    /// 第几页再加几）、同步落下的是哪一版。
    private struct RefineJob {
        let pageID: UUID
        let job: PageSolve
        let seed: UInt64
        let landed: CollageNode
    }

    /// 还有精排没回来（命令行 ops 的 idle、自检、实时桥等它；界面不看 —— 照片已经落下了，按钮不用灰）。
    var isRefining: Bool { !pendingRefines.isEmpty }

    /// 这一次的精排（moveCells / addPhotos 返回的号）还没回来。
    func isRefining(_ ticket: Int) -> Bool { pendingRefines.contains(ticket) }

    /// 同步落下以后在后台精排（S1 挪照片 / 加照片、F3「拼图 (N)」分跨页）。审查发现（R1#2）：以前这几样整个放在后台、
    /// 和「换一批」共用 solveGeneration，回来时代号变了就悄悄丢掉 —— 往别的卡片上拖了一张、马上在这一页打个字或者
    /// 拖一下缝、再往另一张卡片拖一张，前面那次挪的 / 加的就没了（F3 更糟：提示说「放了 N 张」，新跨页却一直空着）。
    /// 现在照片当场落下（一步撤销），精排各有各的号：cancelSolveIfRunning / cancelPendingSolve / beginSolve 都不作废它；
    /// 回来时逐页核对，那一页还在、版式和同步落下的完全一样（没被用户动过）才换成精排的，动过的跳过、留用户的
    /// （精排落下之前镜像过的页也就不会被盖掉，R1#4）。不另记撤销：落地之后压的那几步快照里也换上（⌘Z 一步回到操作之前）。
    /// 种子、次数、Context 和以前的后台求解一模一样，最后的版式也一样（门禁）。
    /// 返回精排的号；这几页都是定的（没照片、只有一张，同步那一步就是结果）= nil。
    /// `amend`：精排落下的页上有裁切没带过去（格子比例差太多）时，提示换成哪一句（参数是那几张的 id）。只在状态栏
    /// 还是这次操作那句时换，不盖后来的提示（CR-01：以前精排丢了裁切，提示照样说「裁切留着」）。
    @discardableResult
    private func refinePages(_ jobs: [RefineJob], context ctx: CollageLayout.Context,
                             amend: (@Sendable ([String]) -> String)? = nil) -> Int? {
        let work = jobs.filter { !$0.job.isFixed }
        guard !work.isEmpty else { return nil }
        refineSerial += 1
        let ticket = refineSerial
        pendingRefines.insert(ticket)
        let session = sessionToken
        let epoch = refineEpoch
        let shown = notice
        // 同步落地压的那一步之后又压了几步，回来时只往那几步的快照里补。
        let pushes = undoPushes
        var locked: [UUID: Bool] = [:]
        for page in project.pages where work.contains(where: { $0.pageID == page.id }) { locked[page.id] = page.locked }
        let basis = RefineBasis(project)
        Task { [weak self] in
            let roots = await Task.detached(priority: .userInitiated) {
                work.map { $0.job.run(ctx, seed: $0.seed) }
            }.value
            guard let self, self.refineEpoch == epoch else { return }
            self.pendingRefines.remove(ticket)
            guard self.sessionToken == session else { return }
            let lost = self.landRefined(Array(zip(work, roots)), locked: locked, since: pushes, basis: basis)
            if let amend, !lost.isEmpty, self.notice == shown { self.setNotice(amend(lost)) }
        }
        return ticket
    }

    /// 精排是按哪张画布、哪套样式、哪种模式算的。回来时工程（或撤销 / 重做的快照）不是这一套就不落（审查：精排期间
    /// 换装订、套规格、改画布、切单张，按旧参数算的树原样落到新画布上 —— 平铺算的跨页落到胶装上照片压中缝、
    /// 换装订那一下的「压中缝」提示也漏掉它；跨页的树落到单张上）。只看这几样：页还是那一页、树还是同步那一版，
    /// 别的（标题、托盘）不影响版式。
    private struct RefineBasis: Equatable {
        let canvas: CollageCanvas
        let style: CollageStyle
        let mode: CollageMode
        init(_ p: CollageProject) { canvas = p.canvas; style = p.style; mode = p.mode }
    }

    /// 精排回来：逐页核对（见 refinePages），对得上的换成精排的。返回落下了的页上哪几张的裁切没带过去（提示点名用）。
    @discardableResult
    private func landRefined(_ done: [(RefineJob, CollageNode)], locked: [UUID: Bool], since pushes: Int,
                             basis: RefineBasis) -> [String] {
        let onCanvas = page?.id
        let keep = selectedCell?.photoID
        let refined = done.filter { $0.1 != $0.0.landed }.map { RefinedPage(id: $0.0.pageID, from: $0.0.landed, to: $0.1) }
        guard !refined.isEmpty else { return [] }
        var lost: [String] = []
        var landed: [RefinedPage] = []
        // 工程里不在了的页（删掉了、撤销到操作之前、清空了托盘）：快照里的照样补（之后撤销 / 重做回来就是精排的）。
        var absent: [RefinedPage] = []
        let sameBasis = RefineBasis(project) == basis
        for r in refined {
            guard let i = project.pages.firstIndex(where: { $0.id == r.id }) else {
                absent.append(r)
                continue
            }
            guard sameBasis else { continue }
            let now = project.pages[i]
            // 用户动过这一页（打字、拖缝、换一批、镜像、撤销、改成散落版、锁住……）：留用户的。
            guard now.root == r.from, now.locked == locked[r.id], !now.freeform, now.contactSheet == nil else { continue }
            // 画布上这一页正在裁切（双击进去、还没挪）、正在拖缝（连续编辑按路径改树）：不在手底下换树。
            if now.id == onCanvas, cropEditing || continuousEditDepth > 0 { continue }
            project.pages[i].root = r.to
            landed.append(r)
            if let job = done.first(where: { $0.0.pageID == r.id })?.0.job { lost += job.droppedCrops(in: r.to) }
        }
        // 落地之后又压的几步（改别的跨页、改标题……）：快照里这一页还是同步那一版的也换上精排的 —— 撤销那一步只退那一步，
        // 不连精排一起退。只补落下了的页和工程里不在了的页：用户动过的页（镜像了、拖了缝），撤销回去应该是他看到过的那一版。
        // 操作之前那一步的快照里是操作之前的版，对不上，不碰。
        let later = min(max(0, undoPushes - pushes), undoStack.count)
        for s in undoStack.indices.suffix(later) { undoStack[s] = Self.patched(undoStack[s], landed + absent, basis: basis) }
        // 重做栈（精排回来之前撤销了：工程里是操作之前的版，这一页对不上）：重做回来的那一版里还是同步那一版的，换上精排的。
        for s in redoStack.indices { redoStack[s] = Self.patched(redoStack[s], refined, basis: basis) }
        guard !landed.isEmpty else { return [] }
        if let onCanvas, landed.contains(where: { $0.id == onCanvas }) {
            // 画布上这一页换了树：选中跟着那张照片走（找不到就清掉）；备选作废（画布上已经不是其中的任何一版）。
            let root = page?.root
            selection = keep.flatMap { id in root?.leafPaths().first { root?.node(at: $0)?.cell?.photoID == id } }
            clearAlternatives()
        }
        commitEdit()
        return lost
    }

    private struct RefinedPage {
        let id: UUID
        let from: CollageNode
        let to: CollageNode
    }

    /// 快照里这几页（按 id）还是同步落下的那一版的，换成精排的（快照的画布、样式、模式不是精排算的那一套就不动）。
    private static func patched(_ snapshot: CollageProject, _ landed: [RefinedPage], basis: RefineBasis) -> CollageProject {
        guard !landed.isEmpty, RefineBasis(snapshot) == basis else { return snapshot }
        var out = snapshot
        for l in landed {
            guard let j = out.pages.firstIndex(where: { $0.id == l.id }), out.pages[j].root == l.from else { continue }
            out.pages[j].root = l.to
        }
        return out
    }

    /// 这几张照片从一棵树里拿掉（按照片 id 一张张找、一张张删：删一格上面那一刀会合并，按路径删第二格就错了）。
    /// 拿空了 = 这一页的空版。
    private func removing(_ ids: [String], from root: CollageNode) -> CollageNode {
        var out = root
        for id in ids {
            guard let path = out.leafPaths().first(where: { out.node(at: $0)?.cell?.photoID == id }) else { continue }
            out = out.isLeaf ? CollageLayout.blankRoot(for: project.canvas)
                             : CollageLayout.remove(at: path, from: out, canvas: project.canvas)
        }
        return out
    }

    /// 几格照片插进一页（各自插在那一页最大的照片格旁边：宽格往右劈、高格往下劈；有空照片格先放进最大的空格）——
    /// 有锁定格时 solveKeepingLocks 从这棵树出发重排没锁的，没锁时它只是压字的来源。
    private func inserting(_ cells: [CollageCell], into root: CollageNode) -> CollageNode {
        var out = root
        for cell in cells {
            let frames = CollageLayout.pageGeometry(out, canvas: project.canvas, style: project.style).frames
            if let slot = frames.filter({ $0.cell.kind == .photo && $0.cell.photoID == nil }).max(by: { $0.rect.area < $1.rect.area }) {
                out.update(at: slot.path) { $0.cell = cell }
                continue
            }
            let photoFrames = frames.filter { $0.cell.kind != .text }
            guard let anchor = (photoFrames.isEmpty ? frames : photoFrames).max(by: { $0.rect.area < $1.rect.area }) else {
                out = .leaf(cell)
                continue
            }
            out = CollageLayout.insert(cell, at: anchor.path, edge: anchor.rect.aspect >= 1 ? .right : .bottom, into: out)
        }
        return out
    }

    /// 一页加上这几格照片以后要怎么排（S1）：同「加进现在的版式（重排）」—— 照片 + 这一页的文字格重新求解，有锁定格的保住锁定格。
    /// 手调从插过的树带（挪过来的照片带着自己的字、景别、形状），可格子比例按插之前那一页量：插过的树上最大那格已经
    /// 劈成两半，量它的话那张（多半是精心裁过的主图）的裁切总被比例门挡掉（M-01）。
    private func joinJob(_ page: CollagePage, adding cells: [CollageCell]) -> PageSolve {
        let map = photoMap
        let joined = inserting(cells, into: page.root)
        let photos = Self.unique(page.root.photoIDs + cells.compactMap(\.photoID)).compactMap { map[$0] }
        return PageSolve(photos: photos, texts: page.root.leaves.filter { $0.kind == .text }, locks: joined,
                         fallback: joined, carry: joined, carryAspects: page.root)
    }

    /// 散落版目标：放一张相纸（散落版不画切分树，插进树里就看不见了），放在相纸少的那半页正中（跨页正中是中缝）。
    private func photoItems(_ ids: [String], into page: CollagePage) -> [CollageItem] {
        var items = page.items
        for id in ids {
            guard let photo = photoMap[id] else { continue }
            let others = items.filter { $0.kind == .photo }
            let leftCount = others.filter { $0.cx < 0.5 }.count
            let x: Double = project.canvas.seams == .fold ? (leftCount <= others.count - leftCount ? 0.25 : 0.75) : 0.5
            items.append(Self.photoItem(photo, frame: page.scatter?.frame ?? .polaroid, at: CGPoint(x: x, y: 0.5)))
        }
        return items
    }

    /// S1：当前跨页上这几格的照片挪到第 target 个跨页（从 0 起；可以挪多张，一步撤销）。当场落下（同旧 moveSelectedPhoto）：
    /// 照片插进目标页（插在最大那格旁边、有空照片格先放空格），原跨页拿掉那几格、收拢（一页只剩一张 = 放右页、左页留白，
    /// 求解器单张那一支）；之后两页在后台按「加进现在的版式（重排）」那套精排（保住锁定格，refinePages），不另记撤销。
    /// 目标是散落版照旧放相纸。挪过去的照片裁切、锁定、完整显示清掉，字跟着照片走。返回精排的号（实时桥等它）。
    @discardableResult
    func moveCells(_ paths: [[Int]], toPage target: Int) -> Int? {
        if refuseWhileEditingCover("挪到别的跨页") { return nil }
        guard let source = page, !source.freeform, source.contactSheet == nil,
              project.pages.indices.contains(target), target != pageIndex else { return nil }
        var seen = Set<String>()
        var moved: [CollageCell] = []
        for path in paths {
            guard var cell = source.root.node(at: path)?.cell, cell.kind == .photo, let id = cell.photoID,
                  seen.insert(id).inserted else { continue }
            cell.crop = nil
            cell.locked = false
            cell.contain = false
            moved.append(cell)
        }
        guard !moved.isEmpty else { return nil }
        let destination = project.pages[target]
        guard destination.contactSheet == nil else {
            setNotice("第 \(target + 1) 个\(pageUnit)是印样：照片按拍摄先后排，拖进那一页的片条里")
            return nil
        }
        // 还在算的这一页「换一批」里带着这几张：算完回来它们就两个跨页上都有了。
        cancelSolveIfRunning()
        let ids = moved.compactMap(\.photoID)
        let map = photoMap
        let rest = removing(ids, from: source.root)
        let restPhotos = rest.photoIDs.compactMap { map[$0] }
        var jobs = [PageSolve(photos: restPhotos, texts: rest.leaves.filter { $0.kind == .text }, locks: rest,
                              fallback: rest, carry: source.root)]
        if !destination.freeform { jobs.append(joinJob(destination, adding: moved)) }
        // 种子同以前（solvePages）：这一次加一，源页 +0、目标页 +1。
        let ctx = spreadContext
        solveSeed &+= 1
        let seeds = jobs.indices.map { solveSeed &+ UInt64($0) }
        let landed = zip(jobs, seeds).map { $0.landing(ctx, seed: $1) }
        pushUndo()
        project.pages[pageIndex].root = landed[0]
        if destination.freeform {
            project.pages[target].items = photoItems(ids, into: destination)
        } else {
            project.pages[target].root = landed[1]
        }
        selection = nil
        clearAlternatives()
        commitEdit()
        let what = ids.count == 1 ? "" : " \(ids.count) 张"
        // 两页其余照片的裁切、景别、形状照旧（PageSolve.run 按照片 id 带回去；格子比例差太多的那几张裁切回到自动，
        // 提示里点名：定的页同步这一步就知道，要精排的页落下时再换那一句）。
        let head = "已移到第 \(target + 1) 个\(pageUnit)\(what)（两页重排了，"
        let tail = "；⌘Z 撤回这次挪动）" + (destination.freeform ? "：放在照片少的那半页，拖到想要的位置" : "")
        let now = zip(jobs, landed).flatMap { $0.droppedCrops(in: $1) }
        setNotice(head + Self.keptNote("其余照片", lost: now) + tail)
        let pageIDs = [source.id, destination.id]
        return refinePages(jobs.indices.map { RefineJob(pageID: pageIDs[$0], job: jobs[$0], seed: seeds[$0], landed: landed[$0]) },
                           context: ctx, amend: { head + Self.keptNote("其余照片", lost: now + $0) + tail })
    }

    /// 挪 / 加照片提示里「手调留着」那半句（CR-01）：裁切都带过去了 = 「裁切、景别留着」；格子比例变了太多、裁切回到
    /// 自动的点名（多了只点前三张）。
    nonisolated static func keptNote(_ who: String, lost: [String]) -> String {
        let kept = who + "的裁切、景别留着"
        let names = unique(lost)
        guard !names.isEmpty else { return kept }
        let shown = names.count > 3 ? names.prefix(3).joined(separator: "、") + " 等 \(names.count) 张"
                                    : names.joined(separator: "、") + " "
        return kept + "，只有 \(shown)的格子形状变了太多、裁切回到自动"
    }

    /// S1：托盘里的几张放进第 target 个跨页（从 0 起），同「加进现在的版式（重排）」：当场插进去（有空照片格先放空格、
    /// 没有就插在最大那格旁边；全空的跨页放一张 = 求解器单张那一支），之后在后台精排（保住锁定格，refinePages）；
    /// 散落版放相纸。相册里已经排在别的跨页上的不放（F5，说一句），已经在这个跨页上的跳过。一步撤销，画面不跳过去。
    /// 返回精排的号（实时桥等它）。
    @discardableResult
    func addPhotos(_ ids: [String], toPage target: Int) -> Int? {
        guard project.pages.indices.contains(target) else { return nil }
        let map = photoMap
        let destination = project.pages[target]
        let here = Set(destination.photoIDs)
        let wanted = Self.unique(ids).filter { map[$0] != nil && !here.contains($0) }
        var elsewhere: [(id: String, page: Int)] = []
        if isAlbum {
            for id in wanted {
                if let at = project.pages.indices.first(where: { $0 != target && project.pages[$0].photoIDs.contains(id) }) {
                    elsewhere.append((id, at))
                }
            }
        }
        let fresh = wanted.filter { id in !elsewhere.contains { $0.id == id } }
        if let first = elsewhere.first { setNotice(Self.otherSpreadNotice(first.id, page: first.page, count: elsewhere.count)) }
        guard !fresh.isEmpty else { return nil }
        guard destination.contactSheet == nil else {
            setNotice("第 \(target + 1) 个\(pageUnit)是印样：照片按拍摄先后排，拖进那一页的片条里")
            return nil
        }
        cancelSolveIfRunning()
        let skipped = elsewhere.first.map { "；" + Self.otherSpreadNotice($0.id, page: $0.page, count: elsewhere.count) } ?? ""
        if destination.freeform {
            pushUndo()
            project.pages[target].items = photoItems(fresh, into: destination)
            commitEdit()
            setNotice("第 \(target + 1) 个\(pageUnit)加了 \(fresh.count) 张" + skipped)
            return nil
        }
        // 种子同以前（solvePages）：这一次加一。
        let job = joinJob(destination, adding: fresh.map { CollageCell.photo($0) })
        let ctx = spreadContext
        solveSeed &+= 1
        let seed = solveSeed
        let landed = job.landing(ctx, seed: seed)
        pushUndo()
        project.pages[target].root = landed
        // 加进的是画布上这一页（编辑封面时画布上是封面，不算）：选中、备选作废。
        if destination.id == page?.id {
            selection = nil
            clearAlternatives()
        }
        commitEdit()
        let head = "第 \(target + 1) 个\(pageUnit)加了 \(fresh.count) 张，重排了（"
        let now = job.droppedCrops(in: landed)
        setNotice(head + Self.keptNote("原有照片", lost: now) + "）" + skipped)
        return refinePages([RefineJob(pageID: destination.id, job: job, seed: seed, landed: landed)], context: ctx,
                           amend: { head + Self.keptNote("原有照片", lost: now + $0) + "）" + skipped })
    }

    /// 命令行 landbench（审查 R1#2 的修法要量的）：同步落地那一步在每个网格跨页上的主线程耗时（毫秒）——
    /// 拿掉第一张以后源页那一版（removing + 收拢 / 单张那一支）、托盘里一张没上版的插进来（inserting，没有空闲的就不量）、
    /// 这一页的照片当成 F3 的新跨页按 quickTries 搜（种子 1…reps，中位数和最慢的：最慢的那次可能撞上求解器放宽范围
    /// 再搜 2000 次的那一支）；另附精排（16000 次，后台跑）一次要多久作对照。
    func landingBench(reps: Int = 7) -> [String] {
        let ctx = spreadContext
        let map = photoMap
        let used = usedPhotoIDs
        let spare = project.photos.first { !used.contains($0.id) }
        let blank = CollageLayout.blankRoot(for: project.canvas)
        func ms(_ body: () -> Void) -> Double {
            let t0 = DispatchTime.now().uptimeNanoseconds
            body()
            return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        }
        func median(_ xs: [Double]) -> Double { xs.sorted()[xs.count / 2] }
        let n = max(1, reps)
        var lines: [String] = []
        for (i, p) in project.pages.enumerated() where !p.freeform && p.contactSheet == nil {
            let ids = p.root.photoIDs
            guard let first = ids.first else { continue }
            let remove = median((0..<n).map { _ in
                ms {
                    let rest = removing([first], from: p.root)
                    let job = PageSolve(photos: rest.photoIDs.compactMap { map[$0] }, texts: rest.leaves.filter { $0.kind == .text },
                                        locks: rest, fallback: rest, carry: p.root)
                    _ = job.landing(ctx, seed: 1)
                }
            })
            let insert = spare.map { s in median((0..<n).map { _ in ms { _ = joinJob(p, adding: [.photo(s.id)]).landing(ctx, seed: 1) } }) }
            let fresh = PageSolve(photos: ids.compactMap { map[$0] }, fallback: blank)
            let quick = (0..<n).map { k in ms { _ = fresh.landing(ctx, seed: UInt64(k + 1)) } }
            let full = ms { _ = fresh.run(ctx, seed: 1) }
            let insertText = insert.map { String(format: "%.2f", $0) } ?? "—"
            lines.append(String(format: "  跨页 %d（%d 张）：拿掉一张 %.2f ms · 插一张 %@ ms · F3 同步（%d 次）中位 %.1f ms、最慢 %.1f ms"
                                + " · 精排（16000 次，后台）%.0f ms",
                                i, ids.count, remove, insertText, PageSolve.quickTries, median(quick), quick.max() ?? 0, full))
        }
        return lines
    }

    /// 跨页条、提示里的单位：相册 = 跨页，单张拼图的几页 = 页。
    private var pageUnit: String { isAlbum ? "跨页" : "页" }

    /// 挪了页之后（还是同一页，下标变了）：pageIndex 跟着它，不清选中、备选（S2）。
    private func followCurrentPage(_ id: UUID?) {
        guard let id, let i = project.pages.firstIndex(where: { $0.id == id }), i != pageIndex else { return }
        movePageIndexQuietly(to: i)
    }

    /// 只换 pageIndex、不走它的 didSet（不退出封面编辑、不清选中和备选）：还是同一页只是下标变了，或者编辑封面时换的是
    /// 封面底下那一页（画布上是封面，选中、备选都是封面的）。
    private func movePageIndexQuietly(to index: Int) {
        guard index != pageIndex else { return }
        pageIndexFollowsPage = true
        pageIndex = index
        pageIndexFollowsPage = false
    }

    /// pageIndex 指着的那个跨页的 id（编辑封面时也是封面底下那一页，不是封面）：挪、删、撤销之后按它跟回去。
    /// 以前用 page?.id —— 编辑封面时那是封面的 id，在 pages 里找不到，跟不回去（R1#7、R3#4）。
    private var currentSpreadID: UUID? {
        project.pages.indices.contains(pageIndex) ? project.pages[pageIndex].id : nil
    }

    /// S2：几个跨页一起挪（语义同 SwiftUI 的 onMove：destination 是挪之前的下标，挪到它前面；= 页数是挪到最后），
    /// 一步撤销；画面停在原来那一页上（pageIndex 跟着它走）。锁住的照样能挪（锁的是编排）。
    func movePages(_ indices: IndexSet, to destination: Int) {
        let reordered = CollageAlbum.moved(project.pages, from: indices, to: destination)
        guard reordered.map(\.id) != project.pages.map(\.id) else { return }
        let current = currentSpreadID
        pushUndo()
        project.pages = reordered
        followCurrentPage(current)
        commitEdit()
    }

    /// S2：几个跨页一起删，一步撤销。当前页还在就停在它上面；当前页删了停在删掉那一段后面的第一页（没有就最后一页）。
    /// 锁住的照样能删。编辑封面时删的正好是封面底下那一页：接着编辑封面，底下换成同样那一页，封面的选中不清。
    func deletePages(_ indices: IndexSet) {
        let gone = IndexSet(indices.filter { project.pages.indices.contains($0) })
        guard !gone.isEmpty else { return }
        let current = currentSpreadID
        let currentGone = gone.contains(pageIndex)
        let before = gone.filter { $0 < pageIndex }.count
        pushUndo()
        project.pages = project.pages.enumerated().filter { !gone.contains($0.offset) }.map(\.element)
        if currentGone {
            let next = max(0, min(pageIndex - before, project.pages.count - 1))
            if editingCover {
                movePageIndexQuietly(to: next)
            } else {
                pageIndex = next
                finishCropEditForNavigation()
                selection = nil
                clearAlternatives()
            }
        } else {
            followCurrentPage(current)
        }
        commitEdit()
    }

    /// S3：第 index 个跨页左右镜像（CollageAlbum.mirrored：只翻几何，照片不翻像素、取景不变、字的左右对齐不变）。
    /// 一步撤销；再做一次翻回来。印样不翻（按拍摄先后排的片条）。
    func mirrorPage(_ index: Int) {
        mirrorPages(IndexSet(integer: index))
    }

    /// 几个跨页一起镜像（整本概览里多选了右键「镜像」）：一步撤销；印样跳过（全是印样就说一句）。
    func mirrorPages(_ indices: IndexSet) {
        let valid = indices.filter { project.pages.indices.contains($0) }
        guard !valid.isEmpty else { return }
        let flip = valid.filter { project.pages[$0].contactSheet == nil }
        guard !flip.isEmpty else {
            setNotice("印样按拍摄先后排，不镜像")
            return
        }
        // 画布上正在编辑的这一页翻了：选中、备选作废（编辑封面时画布上是封面，跨页条右键翻它底下那个跨页不动封面的选中）。
        let onCanvas = !editingCover && flip.contains(pageIndex)
        if onCanvas { cancelSolveIfRunning() }
        pushUndo()
        for i in flip { project.pages[i] = CollageAlbum.mirrored(project.pages[i]) }
        if onCanvas {
            selection = nil
            clearAlternatives()
        }
        commitEdit()
        let skipped = valid.count - flip.count
        if flip.count == 1, skipped == 0, let index = flip.first {
            setNotice("第 \(index + 1) 个\(pageUnit)左右镜像了（照片本身没翻；再镜像一次翻回来）")
        } else {
            setNotice("\(flip.count) 个\(pageUnit)左右镜像了（照片本身没翻；⌘Z 一次撤回）"
                      + (skipped > 0 ? "；印样 \(skipped) 个没翻" : ""))
        }
    }

    /// S4 的缓存：这一页、这一边算出来的几种切法（第 0 个是算的时候的样子），现在用的是第几个。换页、编辑过（工程版本号
    /// 变了）就作废，下次重算。
    private struct SideCycle {
        var pageID: UUID
        var side: CollageSpreadSide
        var revision: Int
        var roots: [CollageNode]
        var index = 0
    }
    private var sideCycle: SideCycle?

    /// 单边换版式的结局（实时桥的 side_layout 要分清，同 KitOutcome）。落下来那一刻的撤销计数、深度、提示在回调里当场取
    /// （同 KitLanding：回调之后桥要等主线程下一拍才接着跑，这中间用户按的键会先落下来）。
    enum SideCycleOutcome {
        case landed(pushes: Int, depth: Int, notice: String?)
        /// 这一边换不了（只有一张、有锁住的格子、找不到中缝、没有别的切法、不是相册的网格跨页）：状态栏上那一句。
        case refused(String)
        /// 算的时候被作废（用户做了新的操作、翻了页、换了场次）：没落地、没记撤销。
        case superseded(SupersededBy)
    }

    /// 现在的求解代号（实时桥等 cycleSideLayout 返回的那一票：代号变了 = 被后来的操作作废了）。
    var currentSolveGeneration: Int { solveGeneration }

    /// 实时桥等单边换版式等到了截止时间：那一次还在算、还是最新的一次，就作废它 —— 不在回复「没有落地」之后又悄悄落下来。
    /// 作废了回 true。
    @discardableResult
    func cancelSolve(generation: Int) -> Bool {
        guard isSolving, solveGeneration == generation else { return false }
        cancelPendingSolve()
        return true
    }

    /// S4：只换左页或右页的版式（照片不变、不跨中缝）：这一边的几种结构不同的切法里往前 / 往后轮 step 个。
    /// 第一次在后台算（CollageLayout.sideAlternatives），之后在缓存里轮。婚礼相册的跨页也能换（版式规则管哪几张同页，
    /// 不管这一页怎么切）。这一边只有一张：说「这一页只有一张」。
    /// 第一次算的是画布上这一页，照旧在「后做的说了算」的作废机制里（算的时候用户又编辑了这一页 = 不落）。
    /// `outcome` 在每种结局里恰好调一次（缓存里轮、当场挡下的当场调）。返回后台那一次的求解代号（没进后台 = nil）。
    @discardableResult
    func cycleSideLayout(_ side: CollageSpreadSide, step: Int, outcome: ((SideCycleOutcome) -> Void)? = nil) -> Int? {
        if refuseWhileEditingCover("左页、右页分开换版式") {
            outcome?(.refused(notice ?? "正在编辑封面"))
            return nil
        }
        guard let page, let root, !page.freeform, page.contactSheet == nil, project.canvas.seams == .fold else {
            let text = "左页、右页分开换版式只对相册的网格跨页"
            setNotice(text)
            outcome?(.refused(text))
            return nil
        }
        if let c = sideCycle, c.pageID == page.id, c.side == side, c.revision == projectRevision, c.roots.count > 1 {
            applySideCycle(c, step: step)
            outcome?(.landed(pushes: undoPushes, depth: undoDepth, notice: notice))
            return nil
        }
        cancelSolveIfRunning()
        solveSeed &+= 1
        let ctx = context
        let seed = solveSeed
        let ticket = beginSolve()
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                CollageLayout.sideAlternatives(root, side: side, context: ctx, seed: seed)
            }.value
            var end = SideCycleOutcome.superseded(.sessionSwitched)
            defer { outcome?(end) }
            guard let self else { return }
            if ticket.session == self.sessionToken { end = .superseded(.userEdit) }
            guard ticket.generation == self.solveGeneration else { return }
            self.isSolving = false
            guard ticket.session == self.sessionToken, ticket.pageID == self.page?.id else { return }
            let refused: String
            switch result {
            case .notSpread: refused = "这一页找不到中缝那一刀（不是左右两页的跨页）：先点「换一批」"
            case .single: refused = "这一页只有一张"
            case .locked: refused = "\(side.label)有锁住的格子：先解锁再换这一页的版式"
            case .options(let roots):
                guard roots.count > 1 else {
                    refused = "\(side.label)没有别的切法了"
                    break
                }
                self.applySideCycle(SideCycle(pageID: page.id, side: side, revision: self.projectRevision, roots: roots),
                                    step: step)
                end = .landed(pushes: self.undoPushes, depth: self.undoDepth, notice: self.notice)
                return
            }
            self.setNotice(refused)
            end = .refused(refused)
        }
        return ticket.generation
    }

    private func applySideCycle(_ cycle: SideCycle, step: Int) {
        // 走缓存的这一下（Q / A / W / S 第二次起）也是对这一页的编辑：还在算的「换一批」作废，不然它落下来把刚切的盖掉
        // （审查 R1#10）。后台算完走到这里时 isSolving 已经是 false，这一句什么都不做。
        cancelSolveIfRunning()
        var c = cycle
        let n = c.roots.count
        c.index = ((c.index + step) % n + n) % n
        pushUndo()
        setRoot(c.roots[c.index])
        selection = nil
        clearAlternatives()
        commitEdit()
        c.revision = projectRevision
        sideCycle = c
        setNotice("\(c.side.label)换了一种切法（\(c.index + 1)/\(n)；第 1 种是原来的）")
    }

    /// S5：锁住 / 解锁几个跨页（一步撤销）。锁住的「自动编排」、「整本婚礼相册」原样留着。
    func setPagesLocked(_ indices: IndexSet, _ locked: Bool) {
        let change = indices.filter { project.pages.indices.contains($0) && project.pages[$0].locked != locked }
        guard !change.isEmpty else { return }
        pushUndo()
        for i in change { project.pages[i].locked = locked }
        commitEdit()
        setNotice((locked ? "锁住了" : "解锁了") + " \(change.count) 个\(pageUnit)"
                  + (locked ? "：「自动编排」原样留着它们，上面的照片不参与编排" : ""))
    }

    /// S6 相似的线：托盘两两画面距离的中位数（同相册去重的估法，只用已经算好的特征），按托盘和路人信息的版本认缓存。
    /// 键里带 hintsVersion（R1#5）：画面特征是路人信息的后台任务顺手算的，还在算时选中一格只拿到一部分特征的中位数，
    /// 以前按照片 id 缓存住，之后特征算齐了也一直用那个偏的数；还一张都没算好（nil）不缓存。
    private var similarityMedianCache: (key: [String], hints: Int, value: Double)?

    private func similarityMedian() -> Double? {
        let head = Array(project.photos.sorted { $0.score > $1.score }.prefix(CollageSelect.dedupeLimit))
        let key = head.map(\.id)
        if let c = similarityMedianCache, c.key == key, c.hints == hintsVersion { return c.value }
        guard let value = CollageSelect.cachedDistanceMedian(head) else { return nil }
        similarityMedianCache = (key, hintsVersion, value)
        return value
    }

    /// S6：换这张照片的候选（选中照片格时「格式 › 换一张」用）：同连拍组（burstGroup）、同一场（take）、画面相似
    /// （Vision 特征距离 < 中位数的 76%，同相册去重的「同地同姿势」）。排序：没用过的在前，同连拍 > 同场 > 相似，同一类按
    /// 分数；废片排最后；客户选中的标出来。只用已经算好的画面特征（路人信息的后台任务顺手算的），不在主线程上现跑 Vision。
    func replacementCandidates(forPhoto id: String, limit: Int = 12) -> [CollageReplacement] {
        guard let target = photoMap[id] else { return [] }
        var pageOf: [String: Int] = [:]
        for (i, p) in project.pages.enumerated() {
            for pid in p.photoIDs where pageOf[pid] == nil { pageOf[pid] = i }
        }
        let median = similarityMedian()
        return CollageAlbum.replacementCandidates(for: target, tray: project.photos, pageOf: pageOf, limit: limit) { p in
            guard let m = median, let d = CollageVision.cachedDistance(target, p) else { return false }
            return d < CollageSelect.samePoseFactor * m
        }
    }

    /// S6：这一格换成 id 那张（一步撤销）：取景回到自动（按人脸）、裁切清掉，字、色调留在格子上。新照片在这一页别的格子里
    /// = 两格对调；相册里在别的跨页的格子里 = 两格对调（那一格换成原来这张，说一句）；只在别的跨页的图层、印样里 = 不换。
    func replacePhoto(at path: [Int], with id: String) {
        if refuseWhileEditingCover("「换一张」") { return }
        guard let root, !isFreeform, !isContactSheet, photoMap[id] != nil,
              let cell = root.node(at: path)?.cell, cell.kind == .photo, cell.photoID != id else { return }
        if let other = root.leafPaths().first(where: { $0 != path && root.node(at: $0)?.cell?.photoID == id }) {
            mutateRoot { r in
                var out = CollageLayout.swapLeaves(r, path, other)
                for p in [path, other] { out.update(at: p) { $0.cell?.framing = .auto; $0.cell?.crop = nil } }
                return out
            }
            selection = path
            return
        }
        let old = cell.photoID
        var swapAt: (page: Int, path: [Int])?
        if isAlbum, let elsewhere = usedOnOtherSpreads([id]).first {
            for (i, p) in project.pages.enumerated() where i != pageIndex && !p.freeform && p.contactSheet == nil {
                if let q = p.root.leafPaths().first(where: { p.root.node(at: $0)?.cell?.photoID == elsewhere }) {
                    swapAt = (i, q)
                    break
                }
            }
            guard swapAt != nil else {
                _ = refuseOtherSpreads([id])
                return
            }
        }
        cancelSolveIfRunning()
        pushUndo()
        project.pages[pageIndex].root.update(at: path) { node in
            node.cell?.photoID = id
            node.cell?.framing = .auto
            node.cell?.crop = nil
        }
        if let s = swapAt {
            project.pages[s.page].root.update(at: s.path) { node in
                node.cell?.photoID = old
                node.cell?.framing = .auto
                node.cell?.crop = nil
            }
        }
        selection = path
        commitEdit()
        if let s = swapAt {
            setNotice("\(id) 原来在第 \(s.page + 1) 个跨页上：两格对调了（那一格换成了 \(old ?? "空格")）")
        }
    }

    // MARK: - 色调样张

    /// 这一页分数最高的照片（没有就托盘里最高的）套每个色调，方形小图。开了照片加网时样张也加网：
    /// 每个色调加网后的明暗不一样，彩色色调会变成同一副墨色纸色 —— 样张照实给看。
    func renderLookThumbs() {
        let map = photoMap
        let pool = (page?.photoIDs ?? []).compactMap { map[$0] }
        guard let hero = (pool.isEmpty ? project.photos : pool).max(by: { $0.score < $1.score }) else { return }
        // 样张 120 像素见方，点距一律不到 3 像素：只调影调不出点（点距不影响），纸色先按页面底色定死。
        var halftone = project.style.halftone
        if let h = halftone {
            halftone?.paper = CollageScreening.paper(h, background: project.style.background)
            halftone?.pitch = 0.001
        }
        let key = sessionToken.uuidString + hero.id + (halftone.map { "|\($0)" } ?? "")
        guard key != lookThumbKey else { return }
        lookThumbKey = key
        var base = project
        base.canvas = CollageCanvas(name: "look", width: 240, height: 240)
        base.style = CollageStyle()
        base.style.margin = 0
        base.style.halftone = halftone
        let page = CollagePage(root: .leaf(.photo(hero.id)))
        base.pages = [page]
        let hints = self.hints
        Task { [weak self] in
            let thumbs = await Task.detached(priority: .utility) { () -> LiveBox<[CollageLook: NSImage]> in
                var out: [CollageLook: NSImage] = [:]
                for look in CollageLook.allCases {
                    var p = base
                    p.style.look = look
                    var opts = CollageRender.Options(scale: 0.5)
                    opts.includeBleed = false
                    if let cg = CollageRender.render(page: page, project: p, hints: hints, options: opts) {
                        out[look] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    }
                }
                return LiveBox(out)
            }.value.value
            guard let self, self.lookThumbKey == key else { return }
            self.thumbs.looks = thumbs
        }
    }

    // MARK: - 风格预设样张

    /// 预设样张该不该重渲：这一页的版式和照片、画布、标题、路人信息。样式滑杆不算（每个预设有自己的样式）。
    var styleThumbSource: String {
        guard let page else { return "" }
        let c = project.canvas
        return "\(sessionToken)|\(page.id)|\(page.root.signature)|\(page.photoIDs.joined(separator: ","))|"
            + "\(page.items.count)|\(page.freeform)|\(c.width)x\(c.height)|\(hintsVersion)|\(project.title)"
            + "|\(project.masthead)|\(project.issue)|\(Self.lookSignature(page))"
            + (page.contactSheet.map { "|cs\($0.hashValue)" } ?? "")
    }

    /// 这一页单独设的色调 + 每格单独设的色调（切分树的 signature 不含它）：改了一页、一格的色调，预设样张、
    /// 模板缩略图要跟着重渲。散落页没有格子色调。
    static func lookSignature(_ page: CollagePage?) -> String {
        guard let page else { return "" }
        let own = page.look.map { "\($0.look.rawValue)\($0.strength)" } ?? "-"
        guard !page.freeform else { return own }
        let cells = page.root.leaves.map { $0.look.map { "\($0.look.rawValue)\($0.strength)" } ?? "" }
        return own + "|" + cells.joined(separator: ",")
    }

    /// 这一页套每个风格预设渲一张小图：预设按钮上直接看到「纸白、墨黑、相纸、画廊」是什么样（以前只有名字，
    /// 点了才知道）。停手 0.3 秒再渲，十几张小图一共几十毫秒。
    func renderStyleThumbs() {
        let key = styleThumbSource
        guard key != styleThumbKey else { return }
        styleThumbKey = key
        styleThumbTask?.cancel()
        guard let page else {
            thumbs.styles = [:]
            return
        }
        var base = project
        base.pages = [page]
        let hints = self.hints
        let scale = min(1, 170 / Double(max(project.canvas.width, project.canvas.height)))
        styleThumbTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let thumbs = await Task.detached(priority: .utility) { () -> LiveBox<[String: NSImage]> in
                var out: [String: NSImage] = [:]
                for preset in CollageStyles.all {
                    var p = base
                    p.style = preset.style
                    var opts = CollageRender.Options(scale: scale)
                    opts.includeBleed = false
                    opts.placeholders = true
                    if let cg = CollageRender.render(page: page, project: p, hints: hints, options: opts) {
                        out[preset.key] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    }
                }
                return LiveBox(out)
            }.value.value
            guard let self, !Task.isCancelled, self.styleThumbKey == key else { return }
            self.thumbs.styles = thumbs
        }
    }

    // MARK: - 模板库缩略图

    /// 用这一页（不够从托盘按分数补）的照片把每个模板套一遍、渲小图。和点下去一样：相册里不套模板
    /// 的画布和样式、不拿别的跨页用过的照片。每个模板按自己的键判断要不要重渲 —— 自带样式和画布的
    /// 模板不跟着这边的样式滑杆重渲（以前拖一下滑杆 34 张全部重渲）。
    func renderTemplateThumbs() {
        let templates = allTemplates
        let album = isAlbum
        var ids = Self.unique(page?.photoIDs ?? [])
        let onPage = Set(ids)
        var otherPages = Set<String>()
        if album {
            for (i, p) in project.pages.enumerated() where i != pageIndex { otherPages.formUnion(p.photoIDs) }
        }
        ids += project.photos.filter { !onPage.contains($0.id) && !otherPages.contains($0.id) }
            .sorted { $0.score > $1.score }.map(\.id)
        let map = photoMap
        let photos = ids.prefix(16).compactMap { map[$0] }
        // 印样模板套用时拿托盘全部（按拍摄先后，相册里别的跨页用了的不拿，见 applyTemplate）：缩略图也拿这么多，
        // 不然「135 整卷」的缩略图只有 16 帧，套下去却是一整卷。
        let rollPhotos = CollageContact.rollOrder(project.photos.filter { !otherPages.contains($0.id) })
        let rollKey = "|roll" + rollPhotos.map(\.id).joined(separator: ",")
        // 按照片集合认（换一批、置顶只改顺序，不用整批重渲）；标题、副标题也算（模板里的 {title}，
        // 以前填了标题缩略图还写着「拾光」）。
        // 套下去会留着这一页、这几张照片单独设的色调（applyTemplate）：缩略图也带上，键里也算上。
        let pageLook = page?.look
        let lookSource = page.flatMap { $0.freeform ? nil : $0.root }
        let lookKey = Self.lookSignature(page)
        let photoKey = photos.map(\.id).sorted().joined(separator: ",") + "|\(hintsVersion)|\(album)"
            + "|\(project.title)|\(project.subtitle)|\(project.masthead)|\(project.issue)|\(lookKey)"
        let styleKey = "|s\(project.style.hashValue)"
        let canvasKey = "|c\(project.canvas.hashValue)"
        var todo: [(CollageTemplate, String)] = []
        for t in templates {
            var key = photoKey + "|\(t.hashValue)"
            if t.contactSheet != nil { key += rollKey }
            if album || t.style == nil { key += styleKey }
            if album || t.canvas == nil { key += canvasKey }
            if templateThumbKeys[t.name] != key { todo.append((t, key)) }
        }
        // 先作废还在渲的那一批（按撤销前的样式在渲的，渲完会把旧样式的图写回来）。
        templateThumbTask?.cancel()
        guard !todo.isEmpty else {
            templateThumbsBusy = false
            return
        }
        var base = project
        base.pages = []
        let hints = self.hints
        let token = sessionToken
        templateThumbsBusy = true
        templateThumbTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.templateThumbsBusy = false } }
            try? await Task.sleep(for: .milliseconds(200))
            // 渲好的先攒着，每 150 ms 一起交一次（以前渲好一张交一张：几十个模板 = 模板库重算几十次）。
            var pending: [TemplateThumb] = []
            var lastFlush = CACurrentMediaTime()
            for (template, key) in todo {
                if Task.isCancelled { return }
                let source = template.contactSheet != nil ? rollPhotos : photos
                let thumb = await Task.detached(priority: .utility) { () -> LiveBox<NSImage?> in
                    LiveBox(Self.templateThumb(template, base: base, photos: source, hints: hints, album: album,
                                               pageLook: pageLook, lookSource: lookSource))
                }.value.value
                guard let self, self.sessionToken == token, !Task.isCancelled else { return }
                if let thumb { pending.append(TemplateThumb(name: template.name, image: thumb, key: key)) }
                if CACurrentMediaTime() - lastFlush >= 0.15 {
                    self.publishTemplateThumbs(&pending)
                    lastFlush = CACurrentMediaTime()
                }
            }
            guard let self, self.sessionToken == token, !Task.isCancelled else { return }
            self.publishTemplateThumbs(&pending)
        }
    }

    private struct TemplateThumb {
        let name: String
        let image: NSImage
        let key: String
    }

    /// 攒着的模板缩略图一次交给模板库（键跟着图一起记：没交出去的下次照样重渲）。
    private func publishTemplateThumbs(_ pending: inout [TemplateThumb]) {
        guard !pending.isEmpty else { return }
        var all = thumbs.templates
        for t in pending {
            all[t.name] = t.image
            templateThumbKeys[t.name] = t.key
        }
        thumbs.templates = all
        pending.removeAll()
    }

    nonisolated private static func templateThumb(_ template: CollageTemplate, base: CollageProject,
                                                  photos: [CollagePhotoRef],
                                                  hints: [String: CollageCrop.Hints], album: Bool,
                                                  pageLook: CollageLookSetting? = nil,
                                                  lookSource: CollageNode? = nil) -> NSImage? {
        var project = base
        if !album {
            if let s = template.style { project.style = s }
            if let c = template.canvas { project.canvas = c }
        }
        var map: [String: CollagePhotoRef] = [:]
        for p in project.photos { map[p.id] = p }
        let ctx = CollageLayout.Context(canvas: project.canvas, style: project.style, photos: map, hints: hints, heroID: nil)
        // 印样自己按容量截（容量自动 = 整卷都上），不按 photoSlots 截。
        let given = template.contactSheet != nil ? photos : Array(photos.prefix(max(1, template.photoSlots)))
        var page = CollageTemplates.apply(template, photos: given, context: ctx, seed: 7)
        // 和 applyTemplate 一样留着页、格单独设的色调。
        if page.look == nil { page.look = pageLook }
        if let lookSource, !page.freeform { page.root = CollageLayout.carryCellLooks(from: lookSource, into: page.root) }
        project.pages = [page]
        let scale = min(1, 300 / Double(max(project.canvas.width, project.canvas.height)))
        var opts = CollageRender.Options(scale: scale)
        opts.includeBleed = false
        opts.placeholders = true
        guard let cg = CollageRender.render(page: page, project: project, hints: hints, options: opts) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    // MARK: - 撤销

    /// coalesce：滑杆连续拖动 0.6 秒内只记一次。只和紧挨着的上一次「也是连续调整」的合并 ——
    /// 刚点完「换一批」马上拖滑杆，不能把滑杆的改动并进换一批那一步（撤销会一次退两步）。
    /// key：改的是哪一项（样式里的那一项、这一页 / 这一格的强度……），只和同一项合并：拖完颗粒马上拖晕光，以前 0.6 秒
    /// 以内就并成一步，撤一下两根滑杆一起回去。没给 key 的（打字、拖图层、取色器……）照旧只和没给 key 的合并。
    /// 滑杆松手时调 endCoalescing（暗房的滑杆、检视器的 CollageSlider）：同一根滑杆松手再拖是新的一步。时间窗留着
    /// 兜底：键盘连按、没有「编辑结束」回调的地方，停手 0.6 秒照旧算新的一步（一次拖动中途停住超过 0.6 秒也会拆开）。
    private func pushUndo(coalesce: Bool = false, key: AnyHashable? = nil) {
        guard !undoGroupOpen else { return }
        let now = Date()
        if coalesce, lastPushCoalesced, key == lastCoalesceKey, now.timeIntervalSince(lastUndoPush) < 0.6 {
            lastUndoPush = now
            return
        }
        lastPushCoalesced = coalesce
        lastCoalesceKey = coalesce ? key : nil
        lastUndoPush = now
        undoStack.append(project)
        undoPushes += 1
        if undoStack.count > 120 { undoStack.removeFirst(undoStack.count - 120) }
        redoStack.removeAll()
        updateUndoFlags()
    }

    /// 几样改动合成一步撤销（交接：进托盘 + 排版 + 套水印）：开头记一步，body 里同步发生的 pushUndo 都
    /// 不再记。body 里发起的求解要自己传 recordUndo: false —— 结果落下来时这里早结束了。什么都没变、
    /// 也没有排版在算：不留空步（重做栈照旧）。
    private func asOneUndoStep(_ body: () -> Void) {
        let before = project
        let redo = redoStack
        pushUndo()
        let generation = solveGeneration
        undoGroupOpen = true
        body()
        undoGroupOpen = false
        let pending = isSolving && solveGeneration != generation
        if !pending, project == before, undoStack.last == before {
            undoStack.removeLast()
            redoStack = redo
            updateUndoFlags()
        }
    }

    /// 一次手势结束（滑杆松手）：下一次连续调整从新的一步开始，不并进刚才那一下（就算同一根滑杆、0.6 秒以内）。
    func endCoalescing() {
        lastPushCoalesced = false
        lastCoalesceKey = nil
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(project)
        restore(previous)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(project)
        restore(next)
    }

    private func restore(_ snapshot: CollageProject) {
        cancelPendingSolve()
        let keepItem = selectedItem
        // 撤销前画面上是哪个跨页（编辑封面时不跟：画布上是封面，底下那页按数字夹）：快照里还有它就跟过去（同挪页以后，
        // R1#6）。以前只按数字夹：[A,B,C,D] 停在 A、把 A 拖到最后（跟到第 4 个）、⌘Z 回到 [A,B,C,D] 却显示 D。
        let current = editingCover ? nil : currentSpreadID
        // 方案栏不跟着撤销走（见方案那一段）：换的是这一版的样子，方案栏留现在的。
        var p = snapshot
        p.variants = project.variants
        if p.watermark != project.watermark { watermarkRevision += 1 }
        project = p
        // 撤回去的那一版和哪个方案一样就标哪个（撤掉「切到方案」以后不再标那个方案「改过」）。
        activeVariantID = currentVariantID
        if let id = current, let i = project.pages.firstIndex(where: { $0.id == id }) {
            pageIndex = i
        } else if editingCover {
            // 还在编辑封面（撤销没拿掉封面）：只夹底下那页的下标，不因为下标变了就退出封面编辑。
            movePageIndexQuietly(to: min(pageIndex, max(0, project.pages.count - 1)))
        } else {
            pageIndex = min(pageIndex, max(0, project.pages.count - 1))
        }
        selection = nil
        // 选中的图层撤销之后还在：接着选着（以前一律清掉，再按 → 就变成「下一版」，整页重排）。
        if let keepItem, page?.items.contains(where: { $0.id == keepItem }) == true {
            selectedItem = keepItem
        } else {
            selectedItem = nil
        }
        cropEditing = false
        cropUndoPending = false
        // 撤销到托盘里有、但这份快照还没抄过亮度 / 黑白的照片（快照比路人信息早）：补上。
        adoptHintFacts()
        // 撤销回去的版不一定是备选里的任何一个：备选作废。
        clearAlternatives()
        lastUndoPush = .distantPast
        updateUndoFlags()
        scheduleProjectSave()
        setNeedsRender()
        schedulePageThumbs()
    }

    private func updateUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    /// 每次编辑之后：存盘 + 重渲。选中的路径如果已经不是一格（删格、换版之后结构变了），清掉。
    private func commitEdit() {
        if let s = selection, isFreeform || isContactSheet || root?.node(at: s)?.isLeaf != true {
            selection = nil
            cropEditing = false
        }
        if let id = selectedItem, page?.items.contains(where: { $0.id == id }) != true {
            selectedItem = nil
        }
        updateUndoFlags()
        scheduleProjectSave()
        setNeedsRender()
        schedulePageThumbs()
    }

    /// 相册跨页条：编辑停下 0.25 秒后给变了的页各渲一张小图（一页几毫秒）。以前每改一下就把所有页全渲一遍：
    /// 30 个跨页就是 30 张整页渲染，和大图预览抢 CPU，还把解码缓存挤掉。
    func schedulePageThumbs() {
        // 暗房开着：页条、方案栏都不在视图树里（暗房底下是自己的底片条）。暗房里改的多半是整组的颗粒、曝光：
        // 相册三十个跨页每停一下全渲一遍，渲了没人看。记一笔，关暗房再补（closeDarkroom）。
        if darkroom != nil {
            thumbsDeferred = true
            return
        }
        scheduleVariantThumbs()
        // 单张拼图有好几页（一键成套出的一期杂志、轮播组图）也要页条。
        guard isAlbum || project.pages.count > 1 else {
            thumbTask?.cancel()
            pageThumbKeys = [:]
            if !pageThumbs.isEmpty { thumbs.pages = [:] }
            return
        }
        // 一页的小图由这一页、工程里别的东西（画布、样式、标题、水印、托盘照片……；别的页不算）、页码、页数、
        // 路人信息和蒙版的版本定（{no} 按页码，没有照片的页 {count}、主图按托盘）。
        var rest = project
        rest.pages = []
        rest.variants = []
        // 封面不画在跨页上：改封面（敲书脊宽、换封面照片）不让每个跨页的小图重渲。
        rest.bookCover = nil
        var shared = Hasher()
        shared.combine(rest)
        shared.combine(hintsVersion)
        shared.combine(masksVersion)
        let base = shared.finalize()
        // 页码、页数只算进用得着它的页（优化分析 A13）：以前每一页的键都带页码和页数，大相册里加 / 删 / 挪一个跨页，
        // 后面几十个跨页的小图全部重渲，其实画面一个像素没变。
        let numbered = Self.thumbsUsePageNumber(rest)
        var todo: [(page: CollagePage, key: Int)] = []
        for (i, page) in project.pages.enumerated() {
            let key = Self.pageThumbKey(page, index: i, count: project.pages.count, shared: base,
                                        numbered: numbered || Self.usesPageNumber(page))
            if pageThumbKeys[page.id] != key || pageThumbs[page.id] == nil { todo.append((page, key)) }
        }
        let live = Set(project.pages.map(\.id))
        thumbTask?.cancel()
        guard !todo.isEmpty || pageThumbs.keys.contains(where: { !live.contains($0) }) else { return }
        let snapshot = project
        let hints = self.hints
        thumbTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let pages = todo.map(\.page)
            // 这一批被新的取代（thumbTask 取消）时后台那一串也停下（优化分析 A13）：Task.detached 不跟着外面的任务取消，
            // 以前工程级的改动（拖样式滑杆）每停一下就起一批、三十个跨页各渲一遍，旧批次全都渲到底才被丢掉。
            // 用一个标记传过去（不抓着那个任务本身：它的结果带 NSImage，不是 Sendable）。
            let stop = CollageCancelFlag()
            let rendered = await withTaskCancellationHandler {
              await Task.detached(priority: .utility) { () -> LiveBox<[UUID: (image: NSImage, complete: Bool)]> in
                let scale = min(1, 260 / Double(max(snapshot.canvas.width, snapshot.canvas.height)))
                var out: [UUID: (image: NSImage, complete: Bool)] = [:]
                for page in pages {
                    if stop.isCancelled { break }
                    var opts = CollageRender.Options(scale: scale)
                    opts.includeBleed = false
                    opts.placeholders = true
                    let report = CollageRender.RenderReport()
                    opts.report = report
                    guard let cg = CollageRender.render(page: page, project: snapshot, hints: hints, options: opts) else { continue }
                    out[page.id] = (NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)), report.missing.isEmpty)
                }
                return LiveBox(out)
              }.value.value
            } onCancel: {
                stop.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            var out = self.thumbs.pages.filter { live.contains($0.key) }
            var keys = self.pageThumbKeys.filter { live.contains($0.key) }
            for item in todo {
                // 渲不出来的页照旧空着（灰块）；缺照片（移动硬盘没插）渲出来的照样显示，但不记键：下次照样重渲，
                // 插上盘就回来了。
                let r = rendered[item.page.id]
                out[item.page.id] = r?.image
                keys[item.page.id] = r?.complete == true ? item.key : nil
            }
            self.pageThumbKeys = keys
            self.thumbs.pages = out
        }
    }

    /// 一页小图的键：这一页 + 工程里别的东西（shared）；页码、页数只在这一页用得着时才算进去（numbered）。
    nonisolated static func pageThumbKey(_ page: CollagePage, index: Int, count: Int, shared: Int, numbered: Bool) -> Int {
        var h = Hasher()
        h.combine(shared)
        if numbered {
            h.combine(index)
            h.combine(count)
        }
        h.combine(page)
        return h.finalize()
    }

    /// 这一页的画面跟不跟页码走。页码不只是 {no}、{issue} 这些占位符：灰条正文、胶带撕口、印样的卷号都拿它当种子
    /// （CollageRender.barOwner、CollageItems、CollageContact）—— 所以只有「纯照片的网格页」（没有文字格、没有压字、
    /// 没有自由图层、不是印样）才算不跟。相册里绝大多数跨页是这种。
    nonisolated static func usesPageNumber(_ page: CollagePage) -> Bool {
        if page.contactSheet != nil || page.freeform || !page.items.isEmpty { return true }
        return page.root.leaves.contains { $0.kind == .text || !$0.overlays.isEmpty }
    }

    /// 工程级的东西里有没有跟页码走的：水印的记号拿页码当种子（CollageWatermarks），开着任何一层就整本都算。
    nonisolated static func thumbsUsePageNumber(_ project: CollageProject) -> Bool {
        project.watermark?.anyLayerOn == true
    }

    // MARK: - 预览渲染（只渲最新的那一次）

    func setViewport(pixels: CGSize) {
        guard pixels.width > 10, pixels.height > 10 else { return }
        let old = viewportPixels
        viewportPixels = pixels
        if abs(old.width - pixels.width) > 8 || abs(old.height - pixels.height) > 8 { setNeedsRender() }
    }

    private var targetScale: Double {
        let sx = Double(viewportPixels.width) / Double(max(1, project.canvas.width))
        let sy = Double(viewportPixels.height) / Double(max(1, project.canvas.height))
        return max(0.05, min(1, min(sx, sy)))
    }

    func setNeedsRender() {
        renderDirty = true
        // 暗房开着：拼图页整页换成了暗房，画布不在视图树里，这张预览没人看 —— 以前暗房里拖一下颗粒、曝光，后面
        // 照样一帧渲一张整页（一次拖 30 下就是 30 张），和暗房的大预览抢 CPU / GPU。先记着脏，关暗房
        // （closeDarkroom）或者实时桥要预览（previewSettled）时再渲。
        guard darkroom == nil else { return }
        startRenderLoop()
    }

    /// 暗房开着、画布预览攒着没渲：实时桥读预览之前先 previewSettled（它会现渲）。
    var previewDeferred: Bool { darkroom != nil && renderDirty && renderTask == nil }

    /// 自检用：画布预览这一张正在后台渲（循环已经取走了工程、还没回来；之后再标的脏不在这一张里）。
    var previewRendering: Bool { renderTask != nil && !renderDirty }

    private func startRenderLoop() {
        guard renderTask == nil else { return }
        renderTask = Task { [weak self] in
            while true {
                guard let self, self.renderDirty else { break }
                // 暗房开着：只渲实时桥要的那一张（renderRequested），渲完就停、接着记着脏（关暗房补渲）。以前循环一被
                // previewSettled 带起来就只看 dirty：AI 写的时候用户在暗房里拖滑杆，每一下都标脏，循环就一直渲下去，
                // 藏在暗房后面一帧一张整页（setNeedsRender 攒着那套白攒了）。
                if self.darkroom != nil && !self.renderRequested { break }
                self.renderRequested = false
                self.renderDirty = false
                // 编辑封面：画布上是整张封面（封底 | 书脊 | 封面，带包边、出血、参考线），不是哪个跨页。
                if self.editingCover, let job = self.coverPreviewJob() {
                    let image = await Task.detached(priority: .userInitiated) { job.render() }.value
                    if let image {
                        self.previewState.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                        self.previewState.scale = job.scale
                    }
                    continue
                }
                guard let page = self.page else {
                    self.previewState.image = nil
                    continue
                }
                let snapshot = self.project
                let hints = self.hints
                let scale = self.targetScale
                var opts = CollageRender.Options(scale: scale)
                opts.includeBleed = false
                opts.guides = self.showGuides
                opts.placeholders = true
                // 预览 = 导出：水印一直画（导出关了「导出带水印」才不画）。
                opts.watermark = true
                let image = await Task.detached(priority: .userInitiated) {
                    CollageRender.render(page: page, project: snapshot, hints: hints, options: opts)
                }.value
                if let image {
                    self.previewState.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                    self.previewState.scale = scale
                }
                // 这一张渲染顺手算好了封面取景、人物挡字那几格的蒙版，而画布角标是按没蒙版的取景缓存的：叫画布重算一次
                // （以前预览一出来整个拼图页都重算，角标跟着就对了；现在预览不经过 store）。
                if self.derived.badges?.waiting.contains(where: CollageMasks.isSettled) == true {
                    self.objectWillChange.send()
                }
            }
            self?.renderTask = nil
        }
    }

    // MARK: - 导出

    var defaultOutputFolder: URL? {
        // 批量页这一场开在存储卡上（审查 S07）：默认的「拼图导出/」在卡上，不给（导出按钮、AI 的 collage_export 都要先选卡外的目录）。
        if onCardSession { return nil }
        return photoDir?.appendingPathComponent(ImageLoader.collageExportSubfolder)
    }

    /// 这个拼图工程的照片文件夹就是批量页开在存储卡上的那一场。
    private var onCardSession: Bool {
        guard let batch, batch.isCardSession, let photoDir, let batchDir = batch.photoDir else { return false }
        return batchDir.standardizedFileURL.path == photoDir.standardizedFileURL.path
    }

    var outputFolder: URL? {
        exportOptions.outputPath.map { URL(fileURLWithPath: $0) } ?? defaultOutputFolder
    }

    // MARK: 导出目录按场次记

    private struct SessionExportFolder: Codable { var folder: String }

    /// 场次目录里的 collage_export.json（没打开文件夹的那份在拼图资料目录）。"" = 这一场选了「用默认」。
    private var exportFolderFile: URL {
        (projectURL ?? stateDir.appendingPathComponent("scratch.json")).deletingLastPathComponent()
            .appendingPathComponent("collage_export.json")
    }

    private func rememberExportFolder(_ path: String?) {
        sessionHasExportFolder = true
        guard let data = try? JSONEncoder().encode(SessionExportFolder(folder: path ?? "")) else { return }
        try? data.write(to: exportFolderFile, options: .atomic)
    }

    /// 换了场次：这一场选过的照旧；没选过的用自己的默认目录 —— 只有升级前记着的那个本来就在这一场的照片文件夹里
    /// 时接着用它（没打开文件夹的那份还没导成过时也照旧）。
    private func restoreExportFolder() {
        let remembered = (try? Data(contentsOf: exportFolderFile))
            .flatMap { try? JSONDecoder().decode(SessionExportFolder.self, from: $0) }?.folder
        sessionHasExportFolder = remembered != nil
        let path: String?
        if let remembered {
            path = remembered.isEmpty ? nil : remembered
        } else if let legacy = legacyOutputPath,
                  photoDir.map({ ExportFolderGuard.isInside(legacy, $0) }) ?? !legacyOutputRetired {
            path = legacy
        } else {
            path = nil
        }
        guard exportOptions.outputPath != path else { return }
        restoringExportFolder = true
        exportOptions.outputPath = path
        restoringExportFolder = false
    }

    /// 升级前全局记着的导出目录：这一场还没选过、现在又不是导到那儿，导出页提一句，免得找不到以前导的东西。
    var legacyExportHint: URL? {
        guard !legacyOutputRetired, !sessionHasExportFolder, let legacy = legacyOutputPath,
              legacy != outputFolder?.path, FileManager.default.fileExists(atPath: legacy) else { return nil }
        return URL(fileURLWithPath: legacy)
    }

    /// 导成过一次：这一场记下现在用的目录，升级前那个目录的过渡到此为止。
    private func retireLegacyExportFolder() {
        guard !legacyOutputRetired, legacyOutputPath != nil else { return }
        if !sessionHasExportFolder { rememberExportFolder(exportOptions.outputPath) }
        legacyOutputRetired = true
        scheduleStateSave()
    }

    var exportBlockedReason: String? {
        if isExporting { return "正在导出" }
        if project.pages.isEmpty { return "还没有版式" }
        if outputFolder == nil, onCardSession { return "照片在存储卡上：先选一个不在卡上的输出目录（或者先导入这张卡）" }
        if outputFolder == nil { return "先选择输出目录" }
        if let why = cardOutputRefusal { return why }
        if case .failure(let bad) = exportPageSelection { return "导出范围：" + bad.message }
        return nil
    }

    /// 这次导哪几个跨页（从 0 起）：nil = 全部（选的正好是全部也算全部，照常出 PDF）。只有相册看「导出 ▾」的范围。
    var exportPageSelection: Result<[Int]?, CollageExportRange.Bad> {
        guard isAlbum else { return .success(nil) }
        return exportRange.resolve(pageCount: project.pages.count, current: pageIndex).map { only in
            guard let only, only.count < project.pages.count else { return nil }
            return only
        }
    }

    /// 输出目录在存储卡上（批量页这一场开在卡上，审查 S07）：给的原因；nil = 照常导。
    var cardOutputRefusal: String? {
        guard onCardSession, let batch, let folder = outputFolder else { return nil }
        return batch.cardDestinationRefusal(folder)
    }

    /// 一次导出的结局：导出按钮看 progressText / lastError，AI 的 collage_export 拿这个。
    struct ExportOutcome {
        /// 写进的目录（开始不了时可能是 nil）。
        var folder: URL?
        /// 写成了的文件名（按页的顺序，相册的 PDF 在最后；失败、取消时只有已经写出的）。
        var files: [String] = []
        var failure: String?
        var cancelled = false
        /// 成品里有退化的地方（exportWarning：缺照片、用了预览图、签名找不到……），导出本身不算失败。
        var warning: String?
        /// 实际用的倍数（exportScale）。
        var scale = 1
    }

    /// 导出按钮（⌘E）。导出前检查（CollagePreflight）里有「拦」的（空照片格、放大超过 150%、页数不合规、同一张用了两次、
    /// 胶装脸压中缝）先不导，exportConfirm 写上前几条等用户点一下（只在有「拦」时问，不是每次都弹）；confirmed = 用户已经点了
    /// 「仍然导出」。只导几个跨页时只看那几个跨页上的（页数是整本的事，不拦）。字出安全区这类「提醒」不弹，列在「导出 ▾」里。
    func export(confirmed: Bool = false) {
        guard exportBlockedReason == nil, case .success(let only) = exportPageSelection else { return }
        let spine = estimatedSpineKey
        if !confirmed {
            // 分析之后改过原图的（修图存回）：先按现在的文件重做预览、画布换成现在的样子，让人看一眼再导（只问这一次）。
            let refreshed = refreshSources(project, pages: only)
            let replaced = SourceRefresh.notice(refreshed)
            // 胶装：字压进中缝带是「拦」（优化分析 A6），要排一遍字才知道在哪（每页低清一遍、不解码照片）；平铺、单张
            // 照旧只算不用排字的那几样（字的事都是提醒，导出完那句后面带一句条数）。正文放不下两种都拦（只排带正文的页）。
            let canvas = project.canvas
            let glued = isAlbum && canvas.seams == .fold && canvas.binding == .glued
            let ask = Self.exportConfirmation(preflight(texts: glued), project: project, pages: only,
                                              askEstimatedSpine: spine != estimatedSpineAsked)
            if ask != nil || replaced != nil {
                exportConfirmTitle = ask?.title ?? "有照片分析之后改过，仍要导出吗？"
                let advice = refreshed.others.isEmpty ? "。画布已经换成现在的样子，看一眼取景再导。"
                    : "。导出读的是盘上现在的文件，和画布上看到的不一定是同一张。"
                exportConfirm = [replaced.map { $0 + advice }, ask?.message]
                    .compactMap { $0 }.joined(separator: "\n\n")
                return
            }
        } else if only == nil {
            // 点了「仍然导出」：书脊是估的这件事这一版问过了。
            estimatedSpineAsked = spine
        }
        exportConfirm = nil
        startExport(project: project, options: exportOptions, name: exportName, reveal: true, pages: only) { [weak self] outcome in
            // 部分导出成了：范围复位成「全部」（优化分析 A7）。以前选过「当前跨页 / 自定义」就一直粘着，之后按 ⌘E 以为整本
            // 重导，实际只写一页、不出 PDF、不出封面。失败、取消的留着（多半要原样再来一次）。
            guard let self, only != nil, outcome.failure == nil, !outcome.cancelled else { return }
            self.exportRange = .all
        }
    }

    /// 这个拼图工程所在的场次目录（layer1 的指纹、换过原图的记录在里面）。
    private var projectSessionDir: URL? { projectURL?.deletingLastPathComponent() }

    /// 这次要导的照片里分析之后改过原图的：重做预览、画布换成现在的样子（SourceRefresh）。pages = nil 是全部（带封面）。
    @discardableResult
    func refreshSources(_ target: CollageProject, pages only: [Int]?) -> SourceRefresh.Outcome {
        guard let dir = projectSessionDir else { return SourceRefresh.Outcome() }
        let pages = only.map { $0.compactMap { target.pages.indices.contains($0) ? target.pages[$0] : nil } }
            ?? target.pages
        var used = Set(pages.flatMap(\.photoIDs))
        if only == nil, let cover = target.bookCover { used.formUnion(cover.photoIDs) }
        let photos = target.photos.filter { used.contains($0.id) }.compactMap { ref in
            ref.previewPath.map { SourceRefresh.Photo(id: ref.id, source: ref.path, preview: $0) }
        }
        let outcome = SourceRefresh.run(photos, sessionDir: dir)
        SourceRefresh.announce(outcome)
        // 后台那一遍刚做完、通知还没轮到时，尺寸也要在导出前换上（没换过原图的场次一步都不多走）。
        if !SourceRefresh.sizes(in: dir).isEmpty { refreshFromBatch() }
        return outcome
    }

    /// 换过原图的照片按现在的尺寸（AI 导的是它自己拿着的那一份工程）。
    private func withCurrentSizes(_ target: CollageProject) -> CollageProject {
        guard let dir = projectSessionDir else { return target }
        let sizes = SourceRefresh.sizes(in: dir)
        guard !sizes.isEmpty else { return target }
        var out = target
        for i in out.photos.indices where out.photos[i].previewPath != nil {
            guard let size = sizes[out.photos[i].id] else { continue }
            out.photos[i].width = Int(size.width)
            out.photos[i].height = Int(size.height)
        }
        return out
    }

    /// 封面的书脊宽还是估的时，「问过了」记的是哪一版：封面 id、几个跨页、估算用的纸厚板厚。不是估的 / 没有封面 = nil。
    private var estimatedSpineKey: String? {
        guard isAlbum, let cover = project.bookCover, cover.spineMM == nil else { return nil }
        return "\(cover.id.uuidString)|\(project.pages.count)|\(cover.sheetMM)|\(cover.boardMM)"
    }

    /// 顶栏、「导出 ▾」底下那个按钮上的字（优化分析 A7）：范围不是全部时写清楚这次导的是哪几个跨页，不再一律叫「导出相册」。
    /// compact = 顶栏窄的那一排。
    func exportButtonTitle(compact: Bool = false) -> String {
        guard isAlbum else { return "导出" }
        guard case .success(let only?) = exportPageSelection else { return compact ? "导出" : "导出相册" }
        let label = CollageExportRange.label(only)
        if compact { return label.count <= 5 ? "导出 \(label)" : "导出 \(only.count) 个" }
        return label.count <= 9 ? "导出第 \(label) 个跨页" : "导出 \(only.count) 个跨页"
    }

    /// 导出按钮悬停的那句：范围不是全部时先说这次只导哪几个、不出 PDF 和封面。
    var exportButtonHelp: String {
        let base = "按导出设置写到输出目录 (⌘E)；旁边的 ▾ 改文件名、文件格式、清晰度、输出目录"
        guard isAlbum, case .success(let only?) = exportPageSelection else { return base }
        return "只导第 \(CollageExportRange.label(only)) 个跨页（不出印刷 PDF、不出封面）；导完范围回到「全部」。要导整本：▾ 里把范围改回「全部」。" + base
    }

    /// 输出目录落在这一场的拍摄文件夹里面、下次分析会扫到（审查 S11，ExportFolderGuard）：拦下的那句话；能导 = nil。
    /// 默认的「拼图导出/」分析时跳过，不拦。startExport 开工前查（导出按钮、MCP、命令行 export: 都走它），面板选完也查。
    func exportFolderRefusal(_ folder: URL) -> String? {
        guard let photoDir, ExportFolderGuard.blockingShoot(folder, among: [photoDir]) != nil else { return nil }
        return Self.folderRefusalText(photoDir)
    }

    private static func folderRefusalText(_ shoot: URL) -> String {
        ExportFolderGuard.refusal(shoot: shoot, what: "拼图", fix: "点「用默认」导出到「\(ImageLoader.collageExportSubfolder)/」")
    }

    /// 批量页最近哪一场的拍摄文件夹装着输出目录：只提醒那一句（不拦）；没有 = nil。
    func exportFolderReminder(_ folder: URL) -> String? {
        ExportFolderGuard.sessionReminder(folder, sessions: batch?.recentSessions ?? [], what: "拼图")
    }

    /// 导出页「选择…」面板选完：在拍摄文件夹里面就不换（原来的目录不动），lastError 说清楚；在最近哪一场的拍摄
    /// 文件夹里只提醒。换成了的话，之前拦下的那句收掉。返回换没换。
    @discardableResult
    func chooseOutputFolder(_ url: URL) -> Bool {
        // 批量页这一场开在存储卡上、选到卡上（审查 S07）：不换，说卡上不写 —— 先于拍摄文件夹那道（拍摄文件夹在卡上，
        // 它里面也在卡上），那句叫人点「用默认」，卡上的一场没有默认目录。
        if onCardSession, let why = batch?.cardDestinationRefusal(url) {
            lastError = why
            return false
        }
        if let why = exportFolderRefusal(url) {
            lastError = why
            return false
        }
        if let photoDir, lastError == Self.folderRefusalText(photoDir) { lastError = nil }
        // 卡上那句（这里或导出时拦下的）不看是哪个目录：拿照片文件夹（就在卡上）算出同一句来比
        if onCardSession, let photoDir, let onCard = batch?.cardDestinationRefusal(photoDir), lastError == onCard {
            lastError = nil
        }
        exportOptions.outputPath = url.path
        if let note = exportFolderReminder(url) { setNotice(note) }
        return true
    }

    /// 导出按钮和 AI 的 collage_export 共用。project 是要导出的那一版（AI 可以直接导存着的方案）；options、name 只管
    /// 这一次（AI 给的倍数、格式不改导出页上的设置）。reveal：做完在访达里选中（AI 调的不弹）。done 在主线程上、
    /// 导出结束时恰好回调一次（开始不了也回，failure 写原因）。返回开始不了的原因，nil = 开始了。
    /// pages：只导这几页（从 0 起；「导出 ▾」的范围）。nil = 全部。部分导出只写那几张跨页图、不出印刷 PDF（缺页的 PDF
    /// 不能拿去印，和 pdfSkippedNote 同一个道理），文件名里的序号还是原来的跨页号。
    @discardableResult
    func startExport(project original: CollageProject, options: ExportOptions, name: String, reveal: Bool,
                     pages only: [Int]? = nil,
                     done: (@MainActor (ExportOutcome) -> Void)? = nil) -> String? {
        func refuse(_ why: String, folder: URL? = nil) -> String {
            done?(ExportOutcome(folder: folder, failure: why))
            return why
        }
        if isExporting { return refuse("正在导出") }
        if original.pages.isEmpty { return refuse("还没有版式") }
        // 分析之后改过原图的：AI、命令行不经过 export() 那一问，这里照样重做预览、按现在的尺寸导，结果里说一句。
        let replaced = SourceRefresh.notice(refreshSources(original, pages: only))
        let snapshot = withCurrentSizes(original)
        // 范围里越界的页丢掉、去重排好；选的正好是全部 = 全部。
        let picked = only.map { Array(Set($0.filter { snapshot.pages.indices.contains($0) })).sorted() }
        if let picked, picked.isEmpty { return refuse("没有要导的跨页（范围里的跨页号都不在这本里）") }
        let subset = picked.flatMap { $0.count < snapshot.pages.count ? $0 : nil }
        guard let folder = outputFolder else {
            return refuse(onCardSession ? "照片在存储卡上：先选一个不在卡上的输出目录（或者先导入这张卡）" : "先选择输出目录")
        }
        // 批量页这一场开在存储卡上、输出目录也在卡上（审查 S07）：不写卡。
        if let why = cardOutputRefusal {
            lastError = why
            return refuse(why, folder: folder)
        }
        // 输出目录在拍摄文件夹里面（全局记住的目录可能是上一场选的；MCP 不经过面板）：建目录之前就拦（审查 S11）
        if let why = exportFolderRefusal(folder) {
            lastError = why
            return refuse(why, folder: folder)
        }
        if let note = exportFolderReminder(folder) { setNotice(note) }
        let hints = self.hints
        // 直接写进输出目录（以前每次先建一个「标题_时间」子目录再往里写）。
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            lastError = "无法创建输出目录: \(error.localizedDescription)"
            return refuse(lastError ?? "无法创建输出目录", folder: folder)
        }
        // 以前写 PDF 时退出 / 崩溃留下的隐藏半截 PDF（.<名字>.pdf.<随机>.tmp，超过 10 分钟没动过的）顺手清掉。
        CollageExport.sweepStalePDFTemps(in: folder)
        let base = exportBase(in: folder, name: name, ext: options.format.ext) {
            Self.exportPlan(base: $0, project: snapshot, options: options, only: subset).allFiles
        }
        let plan = Self.exportPlan(base: base, project: snapshot, options: options, only: subset)
        // 这次真要渲的页（部分导出时只有选中的那几个）。
        let order = plan.indices
        isExporting = true
        exportCancelled = false
        lastError = nil
        progressFraction = 0
        progressText = "导出 0/\(order.count)…"
        let wantPDF = plan.pdf != nil
        let scale = Self.exportScale(canvas: snapshot.canvas, options: options)
        let faults = testExportFailPages
        let pdfFaults = testExportFailPDFEncodePages
        let fakeLowRes = testUnreadableOriginals ?? []
        let failCover = testExportFailCover
        let probe = testExportProbe
        let lanes = min(max(1, order.count), max(1, exportLanesOverride ?? Self.exportLanes()))
        // 导出前检查里的「提醒」有几条（优化分析 A6）：⌘E / 顶栏按钮只问「拦」的，提醒以前在导出时完全不出现 —— 导完那句
        // 后面带一句条数。和导出同时在后台算（要排一遍字），只对相册、印刷画布（「导出 ▾」里有那张清单的）。
        let readable = preflightReadable
        let wantReminders = snapshot.mode == .album || snapshot.canvas.isPrint
        let reminderTask = Task.detached(priority: .utility) { () -> Int in
            guard wantReminders else { return 0 }
            let picked = subset.map(Set.init)
            return CollagePreflight.run(project: snapshot, hints: hints, texts: true, readable: readable).filter { issue in
                guard issue.severity == .warn else { return false }
                guard let picked else { return true }
                return issue.page.map(picked.contains) ?? false
            }.count
        }
        Task { [weak self] in
            var outcome = ExportOutcome(folder: folder, scale: scale)
            defer { done?(outcome) }
            // 不攒位图（30×30cm 跨页 ~100MB 一张）：JPEG 格式记着写出的那一页（写 PDF 时从盘上逐页读），
            // PNG / TIFF 才攒进 PDF 用的那份 JPEG。
            var pdfPages: [CollageExport.PDFPage] = []
            // 没进 PDF 的跨页（从 0 起）：渲染、写盘、编码失败的。有一个就不出 PDF。
            var pdfMissing: [Int] = []
            // 其中跨页文件已经在盘上（列进了 files）、只是没能放进 PDF 的（PNG / TIFF 另编的那份 JPEG 编不出来）。
            var pdfWritten: Set<Int> = []
            var failure: String?
            var lowRes: [String] = []
            var missing: [String] = []
            var signatureLost = false
            var fillerBody = false
            // 一页的渲染 + 写盘（后台）。同时最多 lanes 页在飞（PP-03），结果照页序一页页收：files、PDF 页序、「第一个出错的页」
            // 都和以前一页一页串着时一样；进度按收到的页数走。
            func launch(_ i: Int) -> Task<PageResult, Never> {
                let page = snapshot.pages[i]
                return Task.detached(priority: .userInitiated) { () -> PageResult in
                    probe?.begin(i)
                    defer { probe?.end(i) }
                    var opts = CollageRender.Options(scale: Double(scale))
                    opts.export = true
                    opts.includeBleed = true
                    // 「导出带水印」跟着这个拼图存。
                    opts.watermark = snapshot.watermark?.exportEnabled ?? true
                    let report = CollageRender.RenderReport()
                    opts.report = report
                    guard !faults.contains(i),
                          let image = CollageRender.render(page: page, project: snapshot, hints: hints, options: opts) else {
                        return PageResult(pdfData: nil, error: "第 \(i + 1) 页渲染失败", lowRes: [], missing: [])
                    }
                    do {
                        let data = try Self.writePage(image, files: plan.pages[i], project: snapshot,
                                                      options: options, scale: scale, dir: folder, wantPDF: wantPDF)
                        if pdfFaults.contains(i), case .data? = data, let name = plan.pages[i].first {
                            throw CollageExport.ExportError.pdfEncode(name)
                        }
                        let faked = fakeLowRes.isEmpty ? [] : page.photoIDs.filter(fakeLowRes.contains)
                        return PageResult(pdfData: data, error: nil, lowRes: report.lowRes + faked, missing: report.missing,
                                          signatureLost: Self.signatureLost(report),
                                          fillerBody: Self.fillerBody(report, canvas: snapshot.canvas))
                    } catch {
                        return PageResult(pdfData: nil, error: error.localizedDescription, lowRes: [], missing: [])
                    }
                }
            }
            // 收一页：照页序调（先写完的后面的页等前面的收了再收），每页做的和以前一页一页串着时一样。
            func take(_ i: Int, _ result: PageResult) {
                if let f = result.error, failure == nil { failure = f }
                // 这一页出错时也照实报已经写出的（九宫格 / 轮播先写整张、再写切片，切片写失败时整张已经在盘上了；
                // 文件名是这次新起的，盘上有就是这次写的）
                let written = result.error == nil ? plan.pages[i]
                    : plan.pages[i].filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
                outcome.files += written
                if let data = result.pdfData {
                    pdfPages.append(data)
                } else {
                    pdfMissing.append(i)
                    // 提示跟 files 对得上：在 files 里的跨页不说「没写出来」
                    if !written.isEmpty { pdfWritten.insert(i) }
                }
                lowRes += result.lowRes
                missing += result.missing
                signatureLost = signatureLost || result.signatureLost
                fillerBody = fillerBody || result.fillerBody
            }
            var orphaned = false
            await withTaskGroup(of: (Int, PageResult).self) { group in
                var next = 0
                var running = 0
                var received = 0
                var stopped = false
                // 写完了、前面还有页没写完的（按 order 里的位置）：攒着的只是文件名和小结果，位图早放掉了。
                var ready: [Int: PageResult] = [:]
                var taken = 0
                while true {
                    // 补满：取消了（拼图页关了也算）就不再开新页；已经在渲的照样等它写完、照实列进 files（「已写出的保留」）。
                    while !stopped, running < lanes, next < order.count {
                        if self?.exportCancelled ?? true {
                            stopped = true
                        } else {
                            let n = next
                            let task = launch(order[n])
                            group.addTask { (n, await task.value) }
                            running += 1
                            next += 1
                        }
                    }
                    guard let (n, result) = await group.next() else { break }
                    running -= 1
                    received += 1
                    ready[n] = result
                    while let r = ready.removeValue(forKey: taken) {
                        take(order[taken], r)
                        taken += 1
                    }
                    guard let self else {
                        // 以前这里直接返回；现在可能还有页在渲：等它们写完、列进 files 再返回（不开新页，见上）。
                        orphaned = true
                        continue
                    }
                    // 点了取消以后，还在渲的两三页写完时不改字：「正在取消…」一直留到收尾。
                    if !self.exportCancelled {
                        self.progressFraction = Double(received) / Double(order.count)
                        self.progressText = "导出 \(received)/\(order.count)…"
                    }
                }
            }
            if orphaned {
                outcome.failure = "导出中断（拼图页关了）"
                return
            }
            // 缺页的 PDF 不能拿去印（页序整体前移、文件名照常，最容易直接发给印厂）：有跨页没写出来就不出 PDF。
            if wantPDF, plan.pdf != nil, !pdfMissing.isEmpty, !(self?.exportCancelled ?? true) {
                let note = Self.pdfSkippedNote(pdfMissing, written: pdfWritten)
                failure = failure.map { "\($0)；\(note)" } ?? note
            } else if wantPDF, plan.pdf != nil, !lowRes.isEmpty || !missing.isEmpty, !(self?.exportCancelled ?? true) {
                // 有照片用的不是原图（退回了 1024 预览、或者格子空着）：同一个道理，这样的 PDF 不能拿去印，不出（优化分析 A1）。
                // 跨页图照常留着（已经写了，文件名里看得出是哪几个跨页），算导出失败、说清楚缺哪几张。
                let note = Self.pdfDegradedNote(missing: missing, lowRes: lowRes)
                failure = failure.map { "\($0)；\(note)" } ?? note
            } else if wantPDF, let pdfName = plan.pdf, !pdfPages.isEmpty, !(self?.exportCancelled ?? true) {
                self?.progressText = "生成 PDF…"
                let pdfURL = folder.appendingPathComponent(pdfName)
                let pages = pdfPages
                let pdfError = await Task.detached(priority: .userInitiated) { () -> String? in
                    do {
                        try CollageExport.writePDF(pages: pages, canvas: snapshot.canvas, to: pdfURL,
                                                   title: snapshot.title, cropMarks: options.cropMarks, overwrite: false)
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                }.value
                if let pdfError, failure == nil { failure = pdfError }
                if pdfError == nil { outcome.files.append(pdfName) }
            }
            // 相册封面（C3）：跨页 PDF 之后单独写「名_封面」图和封面 PDF（不进跨页 PDF；部分导出不写，见 exportPlan）。
            if !plan.cover.isEmpty, !(self?.exportCancelled ?? true) {
                self?.progressText = "导出封面…"
                let cover = await Self.exportCover(project: snapshot, options: options, names: plan.cover, folder: folder,
                                                   scale: scale, hints: hints, fakeLowRes: fakeLowRes, failFront: failCover)
                outcome.files += cover.files
                lowRes += cover.lowRes
                missing += cover.missing
                if let e = cover.error, failure == nil { failure = "封面：\(e)" }
            }
            outcome.failure = failure
            let reminders = await reminderTask.value
            guard let self else {
                if outcome.failure == nil { outcome.failure = "导出中断（拼图页关了）" }
                return
            }
            outcome.cancelled = self.exportCancelled
            self.isExporting = false
            self.progressFraction = nil
            if self.exportCancelled {
                self.progressText = "导出已取消（已写出的保留）"
            } else if let failure {
                self.progressText = ""
                self.lastError = "导出失败: \(failure)"
            } else {
                let files = plan.allFiles
                let main = plan.pdf ?? files.first ?? base
                let clean = snapshot.watermark.map { !$0.exportEnabled && $0.anyLayerOn } == true ? "（不带水印）" : ""
                // 部分导出：说清只导了哪几个、没出 PDF（选了「另出印刷 PDF」也不出）。
                let partial = subset.map { "（只导了第 \(CollageExportRange.label($0)) 个跨页"
                    + (snapshot.mode == .album && options.pdf ? "，部分导出不出 PDF）" : "）") } ?? ""
                // 有照片用的不是原图（没勾 PDF、单张拼图走到这里）：不写「导出完成」，那句会被当成「可以交了」（优化分析 A1）。
                let degraded = Set(lowRes).union(missing).count
                let head = degraded > 0 ? "导出了，但有 \(degraded) 张照片用的不是原图（见提示）" : "导出完成"
                let remind = reminders > 0 ? "；导出前检查还有 \(reminders) 条提醒（导出 ▾ 里看）" : ""
                self.progressText = "\(head)\(clean)\(partial) → \(main)" + (files.count > 1 ? "（共 \(files.count) 个文件）" : "") + remind
                    + (replaced.map { "；" + $0 } ?? "")
                self.retireLegacyExportFolder()
                if reveal { AppRuntime.revealInFinder(files.map { folder.appendingPathComponent($0) }) }
            }
            if let warning = Self.exportWarning(missing: missing, lowRes: lowRes, signatureLost: signatureLost,
                                                fillerBody: fillerBody) {
                // 失败了的不让软警告盖掉「导出失败」（以前缺图、用了预览的提示一来，失败就看不见了）。
                if let failure, !self.exportCancelled {
                    self.lastError = "导出失败: \(failure)。另外：\(warning)"
                } else {
                    self.lastError = warning
                }
                outcome.warning = warning
            }
        }
        return nil
    }

    /// 「导出 ▾ › 出看版 PDF」（相册 B · P5，CollageProofPDF）：每个跨页低清一页、页脚印跨页号和照片文件名，写进输出目录
    /// 「名_看版.pdf」（名字同导出：手填的或时间；同名加 -2，不覆盖）。和导出共用「正在导出」：两样不同时跑，取消也是同一个。
    /// folder：写到哪（nil = 输出目录，同导出那几道拦：卡上、拍摄文件夹里不写）；命令行 ops 的 proofpdf 给 --out。
    /// done 在主线程上恰好回一次：成了是文件名，失败 / 取消是那句话。返回开始不了的原因。
    @discardableResult
    func startProofPDF(project snapshot: CollageProject, name: String, folder override: URL? = nil, reveal: Bool,
                       done: (@MainActor (Result<String, CollageExportRange.Bad>) -> Void)? = nil) -> String? {
        func refuse(_ why: String) -> String {
            done?(.failure(CollageExportRange.Bad(message: why)))
            return why
        }
        if isExporting { return refuse("正在导出") }
        guard snapshot.mode == .album, !snapshot.pages.isEmpty else { return refuse("还没有跨页") }
        guard let folder = override ?? outputFolder else {
            return refuse(onCardSession ? "照片在存储卡上：先选一个不在卡上的输出目录（或者先导入这张卡）" : "先选择输出目录")
        }
        if override == nil {
            if let why = cardOutputRefusal ?? exportFolderRefusal(folder) {
                lastError = why
                return refuse(why)
            }
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            lastError = "无法创建输出目录: \(error.localizedDescription)"
            return refuse(lastError ?? "无法创建输出目录")
        }
        CollageExport.sweepStalePDFTemps(in: folder)
        let base = exportBase(in: folder, name: name, ext: "pdf") { [CollageProofPDF.fileName(base: $0)] }
        let file = CollageProofPDF.fileName(base: base)
        let hints = self.hints
        let count = snapshot.pages.count
        isExporting = true
        exportCancelled = false
        lastError = nil
        progressFraction = 0
        progressText = "出看版 0/\(count)…"
        Task { [weak self] in
            var result: Result<String, CollageExportRange.Bad> = .failure(.init(message: "出看版中断（拼图页关了）"))
            defer { done?(result) }
            // 封面（CollageBookCoverRender.proofPage）：有封面就先渲它一页、放在最前面（「封面 · 标题」，names 是封面上的照片）。
            var failure: String?
            var leading: [CollageProofPDF.Page] = []
            if snapshot.bookCover != nil {
                let cover = await Task.detached(priority: .userInitiated) {
                    CollageBookCoverRender.proofPage(project: snapshot, hints: hints)
                }.value
                if let cover { leading = [cover] } else { failure = "封面渲染失败" }
            }
            var pages: [CollageProofPDF.Page] = leading
            for i in 0..<count {
                if failure != nil || self?.exportCancelled ?? true { break }
                let page = await Task.detached(priority: .userInitiated) {
                    CollageProofPDF.render(i, project: snapshot, hints: hints)
                }.value
                guard let page else {
                    failure = "第 \(i + 1) 个跨页渲染失败"
                    break
                }
                pages.append(page)
                guard let self else { return }
                self.progressFraction = Double(i + 1) / Double(count)
                self.progressText = "出看版 \(i + 1)/\(count)…"
            }
            let cancelled = self?.exportCancelled ?? true
            if failure == nil, !cancelled {
                self?.progressText = "写看版 PDF…"
                let url = folder.appendingPathComponent(file)
                let all = pages
                failure = await Task.detached(priority: .userInitiated) { () -> String? in
                    do {
                        try CollageProofPDF.write(all, to: url, title: snapshot.title)
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                }.value
            }
            guard let self else { return }
            self.isExporting = false
            self.progressFraction = nil
            if self.exportCancelled {
                self.progressText = "看版已取消（没写 PDF）"
                result = .failure(.init(message: "取消了"))
            } else if let failure {
                self.progressText = ""
                self.lastError = "看版 PDF 没出来: \(failure)"
                result = .failure(.init(message: failure))
            } else {
                self.progressText = "看版 PDF → \(file)（\(pages.count) 页）"
                result = .success(file)
                if reveal { AppRuntime.revealInFinder([folder.appendingPathComponent(file)]) }
            }
        }
        return nil
    }

    /// 相册有跨页没进 PDF、没生成 PDF 时 failure 里接的一句（pages 从 0 起）。written 是其中跨页文件已经写在盘上
    /// （列进了 files）、只是没能放进 PDF 的：说「图写出来了」，不说「没写出来」。
    nonisolated static func pdfSkippedNote(_ pages: [Int], written: Set<Int> = []) -> String {
        func spreads(_ list: [Int]) -> String {
            let listed = list.prefix(8).map { "\($0 + 1)" }.joined(separator: "、")
            let more = list.count > 8 ? " 等 \(list.count) " : " "
            return "第 \(listed)\(more)个跨页"
        }
        let lost = pages.filter { !written.contains($0) }
        let kept = pages.filter { written.contains($0) }
        var parts: [String] = []
        if !lost.isEmpty { parts.append(spreads(lost) + "没写出来") }
        if !kept.isEmpty { parts.append(spreads(kept) + "的图写出来了、但没能放进 PDF") }
        return "没生成 PDF：" + parts.joined(separator: "，") + "（缺页的 PDF 不能拿去印），处理好以后重新导出"
    }

    /// 相册有照片用的不是原图、没生成 PDF 时 failure 里接的一句（同 pdfSkippedNote 的道理）。
    /// kept：已经写出来的是什么（内页 = 跨页图，封面 = 封面图）。
    nonisolated static func pdfDegradedNote(missing: [String], lowRes: [String], kept: String = "跨页图") -> String {
        var parts: [String] = []
        if !lowRes.isEmpty { parts.append("\(Set(lowRes).count) 张原图读不了、用的是 1024 预览") }
        if !missing.isEmpty { parts.append("\(Set(missing).count) 张照片读不了、格子空着") }
        return "没生成 PDF：" + parts.joined(separator: "，") + "（这样的 PDF 不能拿去印；\(kept)写出来了，只能看个样子），接上原图所在的盘重新导出"
    }

    /// 成品里有退化的地方：说清楚是哪几张、缺了什么（导出本身不算失败）。命令行 renderexport 也打印这一句。
    /// fillerBody = 印刷画布上的正文还是灰条 / 占位字（社交尺寸上那只是纹理，印出来是要被人读的）。
    static func exportWarning(missing: [String], lowRes: [String], signatureLost: Bool,
                              fillerBody: Bool = false) -> String? {
        var parts: [String] = []
        // 两种都有就两种都报（优化分析 A2：以前 if … else if，缺图时用了预览的那几张不说）。
        if !missing.isEmpty {
            parts.append("\(Set(missing).count) 张照片读不了，格子空着：" + Set(missing).sorted().prefix(4).joined(separator: " "))
        }
        if !lowRes.isEmpty {
            parts.append("\(Set(lowRes).count) 张原图读不了，用了 1024 预览（印刷会糊）：" + Set(lowRes).sorted().prefix(4).joined(separator: " "))
        }
        if signatureLost { parts.append(CollageWatermarks.signatureLostWarning) }
        if fillerBody { parts.append(fillerBodyWarning) }
        return parts.isEmpty ? nil : parts.joined(separator: "；")
    }

    static let fillerBodyWarning = "正文还是灰条或占位字：印出来是要被人读的，选中那一块字，在右栏「格式 › 正文」里换成自己的字"

    /// 一个空照片格：kind 是 .photo，却没有照片（没放，或者那张已经不在托盘里）。导出时这一格什么都不画，印出来是一块底色。
    struct EmptySlot: Hashable {
        /// 第几页（从 0 起）。
        var page: Int
        var path: [Int]
    }

    /// 全部页里的空照片格（按页、阅读顺序）。和渲染器网格页 .photo 那一支同一个判断：kind == .photo、photoID 为 nil
    /// 或者不在托盘里。.empty 是有意留白（错落、电影黑边）不算，文字格不算；散落版没分到照片的相纸导出时整张不印
    /// （CollageItems.unprinted），印样整页按片条画，都不会留窟窿，不看。导出按钮的确认框和 MCP collage_export 共用。
    nonisolated static func emptyPhotoSlots(project: CollageProject) -> [EmptySlot] {
        let ids = Set(project.photos.map(\.id))
        var out: [EmptySlot] = []
        for (i, page) in project.pages.enumerated() where !page.freeform && page.contactSheet == nil {
            let frames = CollageLayout.pageGeometry(page.root, canvas: project.canvas, style: project.style).frames
            for f in frames where f.cell.kind == .photo && !f.rect.isEmpty {
                if let id = f.cell.photoID, ids.contains(id) { continue }
                out.append(EmptySlot(page: i, path: f.path))
            }
        }
        return out
    }

    /// 有空照片格时导出前提醒的那句话（确认框、MCP 的 empty_slots 警告用同一句）；没有 = nil。
    nonisolated static func emptySlotWarning(_ slots: [EmptySlot], project: CollageProject) -> String? {
        guard !slots.isEmpty else { return nil }
        let unit = project.mode == .album ? "个跨页" : "页"
        var at = ""
        if project.pages.count > 1 {
            let pages = Set(slots.map(\.page)).sorted()
            let listed = pages.prefix(8).map { "\($0 + 1)" }.joined(separator: "、")
            at = "第 \(listed)" + (pages.count > 8 ? " 等 \(pages.count) " : " ") + unit + "上"
        }
        return "\(at)有 \(slots.count) 个空照片格：导出来是一块底色（预览里的虚线框不会印出来）"
    }

    /// 印刷画布（≥ 150 dpi）上有正文是灰条 / 占位字。
    nonisolated static func fillerBody(_ report: CollageRender.RenderReport, canvas: CollageCanvas) -> Bool {
        canvas.isPrint && report.texts.contains { $0.hasFillerBody }
    }

    /// 这一页该有签名、签名图却读不了（渲染记账里的「签名读不了」）。
    nonisolated static func signatureLost(_ report: CollageRender.RenderReport) -> Bool {
        report.marks.contains { $0.skipped == "签名读不了" }
    }

    func cancelExport() {
        guard isExporting else { return }
        exportCancelled = true
        progressText = "正在取消…"
    }

    /// 固定格式必须钉 en_US_POSIX：系统偏好 12 小时制时，"HH" 会被换成「上午9」，
    /// 文件夹名就成了「春日宴_20260928-上午90228」。
    static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    private struct PageResult {
        var pdfData: CollageExport.PDFPage?
        var error: String?
        var lowRes: [String]
        var missing: [String]
        var signatureLost = false
        var fillerBody = false
    }

    /// 一页落盘：单张按画布切缝写九宫格/轮播；相册每个跨页一张（带出血）。
    /// `wantPDF` 时返回这一页进 PDF 用的 JPEG（JPEG 格式就是写在盘上的那个文件，PNG / TIFF 另编一份数据）。
    /// 文件名：手动填的，或者导出那一刻的时间（精确到秒）。输出目录里已经有同名的就加 -2、-3……
    /// （按这次要写的每一个文件查，不覆盖以前导出的）。`files`：这个名字开头这次要写哪些文件（导出 = exportPlan 的
    /// allFiles，看版 PDF = 那一个）。
    private func exportBase(in folder: URL, name: String, ext: String, files: (String) -> [String]) -> String {
        let typed = Self.cleanFileName(name, ext: ext)
        let root = typed.isEmpty ? Self.stampFormatter.string(from: Date()) : typed
        var candidate = root
        var n = 2
        while n < 1000 {
            let names = files(candidate)
            let taken = names.contains { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
            if !taken { break }
            candidate = "\(root)-\(n)"
            n += 1
        }
        return candidate
    }

    /// 手填的名字：去掉路径符号、首尾空白、开头的点；顺手去掉多打的扩展名。
    nonisolated static func cleanFileName(_ raw: String, ext: String) -> String {
        var name = raw.filter { $0 != "/" && $0 != ":" && !$0.isNewline }
            .trimmingCharacters(in: .whitespaces)
        for suffix in [".\(ext)", ".jpg", ".jpeg", ".png", ".tif", ".tiff", ".pdf"]
        where name.lowercased().hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
            break
        }
        while name.hasPrefix(".") { name.removeFirst() }
        return String(name.prefix(100)).trimmingCharacters(in: .whitespaces)
    }

    /// 这次导出每一页写哪几个文件（都直接在输出目录里，同一个名字开头），相册另有一份 PDF。
    /// 写文件和查重名用同一份清单。
    /// 以后多一种产物（比如封面「名_封面.jpg / .pdf」）：在这里加一个字段，allFiles 里带上它（查重名、「共 N 个文件」、
    /// 访达里选中都看 allFiles），startExport 写完 PDF 之后接着写它、写成了 append 进 outcome.files。
    struct ExportPlan: Sendable {
        /// 每页（从 0 起）写哪几个文件；部分导出时没选的页是空的 —— 页号不重排，文件名里的序号还是原来的跨页号。
        var pages: [[String]]
        /// 相册的印刷 PDF；单张、没勾「另出印刷 PDF」、部分导出 = nil。
        var pdf: String?
        /// 相册封面（CollageBookCover）：「名_封面.<格式>」，勾了 PDF 再加「名_封面.pdf」；没有封面、单张、部分导出 = 空。
        var cover: [String] = []

        /// 这次要渲的页（从 0 起、按顺序）。
        var indices: [Int] { pages.indices.filter { !pages[$0].isEmpty } }

        /// 这次要写的全部文件名（按写的顺序：各页、PDF、封面）。
        var allFiles: [String] { pages.flatMap { $0 } + (pdf.map { [$0] } ?? []) + cover }
    }

    /// only：部分导出时只导这几页（从 0 起；nil = 全部）。部分导出不出 PDF（缺页的 PDF 不能拿去印）。
    nonisolated static func exportPlan(base: String, project: CollageProject, options: ExportOptions,
                                       only: [Int]? = nil) -> ExportPlan {
        let ext = options.format.ext
        let count = project.pages.count
        let picked = only.map(Set.init)
        // 序号的位数 = max(2, 页数的位数)（优化分析 A10）：100 个跨页以上还补两位的话 _100 按名字排在 _11 前面，
        // 印厂按文件名排页序就乱了。不到 100 页和以前一字不差。
        let digits = max(2, String(count).count)
        var pages: [[String]] = []
        for i in 0..<count {
            if let picked, !picked.contains(i) {
                pages.append([])
                continue
            }
            let two = String(format: "%0\(digits)d", i + 1)
            if project.mode == .album {
                pages.append(["\(base)_跨页_\(two).\(ext)"])
                continue
            }
            let name = count > 1 ? "\(base)_\(two)" : base
            var files = ["\(name).\(ext)"]
            switch project.canvas.seams {
            case .grid9:
                files += (1...9).map { "\(name)_九宫格_\($0).\(ext)" }
            case .carousel:
                files += (1...max(1, project.canvas.slides)).map { "\(name)_轮播_\($0).\(ext)" }
            default:
                break
            }
            pages.append(files)
        }
        let pdf: String? = project.mode == .album && options.pdf && only == nil ? "\(base).pdf" : nil
        // 封面：只在导整本时写（部分导出是改了几页补导，封面没变）。
        var cover: [String] = []
        if project.mode == .album, project.bookCover != nil, only == nil {
            cover = ["\(base)_封面.\(ext)"] + (options.pdf ? ["\(base)_封面.pdf"] : [])
        }
        return ExportPlan(pages: pages, pdf: pdf, cover: cover)
    }

    /// `files`：这一页的文件名（exportPlan 给的：第一个是整张，后面是九宫格 / 轮播切片）。
    /// `scale`：image 是按几倍渲的（exportScale）；出血跟着乘。dpi 照画布写：放大的只有社交尺寸，那里的 72 只是个标记。
    /// 印厂规格（canvas.printRules）选了 Adobe RGB：在这里把 sRGB 渲好的图转过去再写（跨页图、PDF 那份都是转过的，ImageIO
    /// 嵌 Adobe RGB 的 ICC）；sRGB（默认、旧工程）converted 原样返回同一张图，输出逐字节不变。规格定了 JPEG 质量就用它。
    nonisolated private static func writePage(_ rendered: CGImage, files: [String], project: CollageProject,
                                              options base: ExportOptions, scale: Int, dir: URL,
                                              wantPDF: Bool) throws -> CollageExport.PDFPage? {
        let canvas = project.canvas
        guard let mainName = files.first else { return nil }
        guard let image = CollageExport.converted(rendered, to: canvas.exportColorSpace) else {
            throw CollageExport.ExportError.encode(mainName)
        }
        var options = base
        if let quality = canvas.printRules?.jpegQuality { options.quality = quality }
        // 加了网的照片：JPEG 质量低于 0.9 网点边上会起振铃（一圈脏点），压到 0.9 以上。
        if project.style.halftone != nil { options.quality = max(0.9, options.quality) }
        if project.mode == .album {
            let url = dir.appendingPathComponent(mainName)
            if options.format == .jpeg {
                guard let data = CollageExport.encode(image, format: .jpeg, quality: options.quality, dpi: canvas.dpi) else {
                    throw CollageExport.ExportError.encode(url.lastPathComponent)
                }
                do { try data.write(to: url, options: .atomic) } catch {
                    throw CollageExport.ExportError.encode(url.lastPathComponent)
                }
                return wantPDF ? .file(url) : nil
            }
            try CollageExport.write(image, to: url, format: options.format, quality: options.quality, dpi: canvas.dpi)
            guard wantPDF else { return nil }
            // PDF 用的那份编不出来要报错（以前返回 nil 不记失败，这一页悄悄从 PDF 里少掉）。
            guard let jpeg = CollageExport.encode(image, format: .jpeg, quality: 0.93, dpi: canvas.dpi) else {
                throw CollageExport.ExportError.pdfEncode(mainName)
            }
            return .data(jpeg)
        }
        let trimmed = CollageExport.trimmed(image, bleed: canvas.bleed * scale) ?? image
        try CollageExport.write(image, to: dir.appendingPathComponent(mainName), format: options.format,
                                quality: options.quality, dpi: canvas.dpi)
        let tileNames = Array(files.dropFirst())
        var tiles: [CGImage] = []
        switch canvas.seams {
        case .grid9:
            tiles = CollageExport.split(trimmed, rows: 3, cols: 3)
        case .carousel:
            tiles = CollageExport.split(trimmed, rows: 1, cols: max(1, canvas.slides))
        default:
            break
        }
        for (tile, name) in zip(tiles, tileNames) {
            try CollageExport.write(tile, to: dir.appendingPathComponent(name), format: options.format,
                                    quality: options.quality, dpi: canvas.dpi)
        }
        return nil
    }

    // MARK: - 印厂规格（相册 B · P1；模型在 CollagePrintSpec.swift）

    /// 「文档 › 画布」菜单里列的：内置的在前，「存成规格…」的在后。
    var printSpecs: [CollagePrintSpec] { CollagePrintSpec.builtin + userPrintSpecs }

    /// 套一套规格（只对相册）：画布换成它的尺寸、出血、安全区、规则，装订换成它的 —— 合成一步撤销。换装订走 setBinding
    /// （换成胶装时整版铺满两页的单张改成「左页日期 + 右页大图」，和点装订的分段一样）。版式按比例缩放，同换画布。
    func applyPrintSpec(_ spec: CollagePrintSpec) {
        guard isAlbum else { return }
        // 整本的事（换尺寸、换装订会重排跨页）：先退出封面编辑（界面、命令行、MCP collage_print_spec 都走这里）。
        setEditingCover(false)
        var target = spec.canvas
        asOneUndoStep {
            target.binding = project.canvas.binding
            setCanvas(target)
            setBinding(spec.binding)
        }
    }

    /// 改这本的规则（页数、首尾单页、中缝带、色彩、JPEG 质量），尺寸、装订不动。coalesce：步进器连着点合成一步撤销；
    /// key：哪一项（规则框每一项各给一个）—— 不带 key 时 0.6 秒内先改页数再切色彩会并成一步（R2#10）。
    func setPrintRules(_ rules: CollagePrintRules, coalesce: Bool = false, key: AnyHashable? = nil) {
        var c = project.canvas
        guard c.printRules != rules else { return }
        c.printRules = rules
        setCanvas(c, coalesce: coalesce, key: key)
    }

    /// 「文档 › 画布」的自定义尺寸（相册填单页的 cm）：跨页宽 = 2 × 单页宽；dpi、出血、安全区、装订、规则照旧，
    /// 名字改成「自定义 单页 30×30cm」。尺寸超出 5–80cm 不改。
    func setPageSizeCM(width: Double, height: Double) {
        let range = CollagePrintSpec.pageCMRange
        guard isAlbum, width.isFinite, height.isFinite, range.contains(width), range.contains(height) else { return }
        var c = project.canvas
        let dpi = max(1, c.dpi)
        c.width = CollageCanvas.px(cm: width * 2, dpi: dpi)
        c.height = CollageCanvas.px(cm: height, dpi: dpi)
        func n(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v) }
        c.name = "自定义 单页 \(n(width))×\(n(height))cm"
        setCanvas(c)
    }

    /// 「存成规格…」：现在的画布（尺寸、出血、安全区、装订、规则）存成一条全局规格，画布名字跟着改成它（菜单上打勾）。
    /// 和自己存过的同名 = 覆盖那一条；和内置的同名加「（我的）」。名字是空的、不是相册 = nil。立刻写 state.json（同模板）。
    @discardableResult
    func savePrintSpec(named raw: String) -> String? {
        guard isAlbum, var name = CollagePrintSpec.cleanName(raw) else { return nil }
        if CollagePrintSpec.builtin.contains(where: { $0.name == name }) { name += "（我的）" }
        var canvas = project.canvas
        canvas.name = name
        canvas.printRules = canvas.printRules ?? .standard
        let spec = CollagePrintSpec(name: name, canvas: canvas)
        if let i = userPrintSpecs.firstIndex(where: { $0.name == name }) {
            userPrintSpecs[i] = spec
        } else {
            userPrintSpecs.append(spec)
        }
        setCanvas(canvas)
        flushStateSave(force: true)
        return name
    }

    /// 删掉一条「存成规格…」存的（内置的删不了）。用着它的画布不变（只是菜单里没有了）。
    func deletePrintSpec(named name: String) {
        guard userPrintSpecs.contains(where: { $0.name == name }) else { return }
        userPrintSpecs.removeAll { $0.name == name }
        flushStateSave(force: true)
    }

    // MARK: - 提示

    func setNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        // 几条合成一条的（交接）长：每 10 个字多留一秒，5～10 秒。
        let seconds = min(10, max(5, Double(text.count) / 10))
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    // MARK: - 持久化：项目（每场次）

    /// 强引用 self：窗口关得快（store 跟着释放）时，这一秒内的改动也要写完再走。
    private func scheduleProjectSave() {
        projectSaveTask?.cancel()
        projectSaveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self.saveProject(inBackground: true)
        }
    }

    /// 立刻落盘（命令行脚本退出前调：延迟保存还没到点进程就退了）。返回这一场的拼图工程现在没存上的原因（nil = 盘上是最新的）。
    @discardableResult
    func flushSaves() -> String? {
        flushProjectSave()
        flushStateSave()
        return projectSaveProblem
    }

    /// 这一场的 collage.json 现在是不是最新的：nil = 是；否则是没存上的原因（写失败、原件读坏了这一场先不存盘）。
    /// 后台那次写的结果在存盘队列上当场记下，flushSaves 等过存盘队列，之后读不用等 lastError 那一拍（审查 S01b）。
    var projectSaveProblem: String? {
        if let refused = projectSaveRefused { return refused }
        guard let url = projectURL else { return nil }
        return projectWriteResult.failure(for: url)
    }

    /// projectSaveProblem 是不是「原件读坏了、这次打开期间不存盘」（不是写失败）：腾空间、再改一下都存不上，
    /// 实时桥的 save_failed 要换一种说法（LiveHandlers.collagePersistReport）。
    var projectSaveIsRefused: Bool { projectSaveRefused != nil }
    /// ⌘Q 退出确认（AppDelegate.swift 的 QuitSaveCheck）：还没到点的那一次现在写；上次写失败（盘满）、之后没再改过的再整份
    /// 写一次（腾出空间以后不用先随便改一下）。返回还没存上的原因：写失败的；原件读坏了、这次打开以后又改过的（改动只在内存里）。
    /// 原件读坏了、一下没动过的不算 —— 不然那种场次每次 ⌘Q 都误问「有改动没存上」。
    func projectUnsavedForQuit() -> String? {
        flushSaves()
        if hasRefusedEdits { return projectSaveProblem }
        guard projectSaveRefused == nil, let url = projectURL, projectWriteResult.failure(for: url) != nil else { return nil }
        saveProject(inBackground: false)
        return projectWriteResult.failure(for: url)
    }

    /// 切场次、移除当前这一场、清历史记录之前（BatchStore.persistBeforeLeaving，AppModel 接到 collageUnsavedWrite）：
    /// 和 projectUnsavedForQuit 一样，还没到点的现在写，上次写失败（盘满）的再整份写一次；还写不上就回原因，批量页拦下不切 ——
    /// 不然 attach 换上新场次的工程，内存里没存上的相册当场就没了。原件读坏了、这一场不存的不在这里算（那一路先问一句，
    /// 见 hasRefusedEdits / refusedUnsavedLabels）。
    func projectUnsavedForLeaving() -> String? {
        flushSaves()
        guard projectSaveRefused == nil, let url = projectURL, projectWriteResult.failure(for: url) != nil else { return nil }
        saveProject(inBackground: false)
        return projectWriteResult.failure(for: url)
    }

    /// 还没到点的那一次现在写；已经交给后台在写的，等它写完再回来（换场次、退出、实时桥回复之前盘上要是最新的）。
    private func flushProjectSave() {
        guard projectSaveTask != nil else {
            Self.saveQueue.sync {}
            return
        }
        projectSaveTask?.cancel()
        projectSaveTask = nil
        saveProject(inBackground: false)
    }

    /// 编码、写盘都在一条串行队列上（大相册的 JSON 编码不再卡主线程）：先交的先写，立刻写的那一次排在后台
    /// 还没写完的后面，盘上最后留下的总是最新的。
    private static let saveQueue = DispatchQueue(label: "local.culling.labelgui.collage-save", qos: .utility)

    private func saveProject(inBackground: Bool) {
        projectSaveTask = nil
        guard let url = projectURL else { return }
        if let refused = projectSaveRefused {
            lastError = refused
            projectRefusedEdits = true
            return
        }
        let snapshot = project
        // 每次 attach 以后第一次保存前，在存盘队列上把原文件复制成 <工程>.bak（不是「写前改名」：中间会有一段
        // 时间文件不存在）：整本被换掉、老版本丢了不认识的方案以后，打开时的那一版还在（审查 S02b）。
        let backup = !projectBackedUp
        projectBackedUp = true
        let result = projectWriteResult
        let write: @Sendable () -> String? = {
            do {
                let data = try JSONEncoder().encode(snapshot)
                if backup { SessionFiles.backup(url) }
                try data.write(to: url, options: .atomic)
                result.record(url, failure: nil)
                return nil
            } catch {
                let message = "拼图项目保存失败: \(error.localizedDescription)"
                result.record(url, failure: message)
                return message
            }
        }
        if inBackground {
            Self.saveQueue.async { [weak self] in
                guard let message = write() else { return }
                Task { @MainActor in self?.lastError = message }
            }
        } else if let message = Self.saveQueue.sync(execute: write) {
            lastError = message
        }
    }

    // MARK: - 持久化：模板 + 默认样式（全局）

    private struct PersistState: Codable {
        var templates: [CollageTemplate] = []
        var style = CollageStyle()
        var canvas = CollageCanvas()
        var export = ExportOptions()
        var layoutStyle: LayoutStyle = .grid
        /// 「存成规格…」的印厂规格；没有 = nil（不写这个键，没存过规格的 state.json 和以前一样）。
        var printSpecs: [CollagePrintSpec]?
        /// `export.outputPath`（升级前全局记的导出目录）不再用了 = true；没有 = 不写这个键。
        var outputPathRetired: Bool?

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            templates = (try? c.decodeIfPresent([CollageTemplate].self, forKey: .templates)) ?? nil ?? []
            style = (try? c.decodeIfPresent(CollageStyle.self, forKey: .style)) ?? nil ?? CollageStyle()
            canvas = (try? c.decodeIfPresent(CollageCanvas.self, forKey: .canvas)) ?? nil ?? CollageCanvas()
            export = (try? c.decodeIfPresent(ExportOptions.self, forKey: .export)) ?? nil ?? ExportOptions()
            layoutStyle = (try? c.decodeIfPresent(LayoutStyle.self, forKey: .layoutStyle)) ?? nil ?? .grid
            outputPathRetired = (try? c.decodeIfPresent(Bool.self, forKey: .outputPathRetired)) ?? nil
            // 哪一条坏了只丢它自己。
            printSpecs = ((try? c.decodeIfPresent([CollageLossy<CollagePrintSpec>].self, forKey: .printSpecs)) ?? nil)?
                .compactMap(\.value)
        }
    }

    private var defaultStyle = CollageStyle()
    private var defaultCanvas = CollageCanvas()
    /// 全局设置有没有改过：没改过退出时不写（以前从没打开拼图 tab 也会把出厂值写回去）。
    private var stateDirty = false
    private var statePath: URL { stateDir.appendingPathComponent("state.json") }

    private func loadState() {
        guard let data = try? Data(contentsOf: statePath) else { return }
        guard let state = try? JSONDecoder().decode(PersistState.self, from: data) else {
            // 整个文件坏了：挪到一边再用默认，别让下次保存把用户模板盖掉。
            let backup = stateDir.appendingPathComponent("state.json.bak")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: statePath, to: backup)
            lastError = "拼图设置文件损坏，已备份为 state.json.bak"
            return
        }
        // 旧版存的模板可能和后来新加的内置模板同名（列表、缩略图按名字认，会串）：加后缀。
        var seen = Set<String>()
        userTemplates = state.templates.compactMap { t -> CollageTemplate? in
            var renamed = t
            renamed.name = userTemplateName(t.name)
            return seen.insert(renamed.name).inserted ? renamed : nil
        }
        defaultStyle = state.style
        defaultCanvas = state.canvas
        legacyOutputPath = state.export.outputPath
        legacyOutputRetired = state.outputPathRetired ?? false
        restoringExportFolder = true
        exportOptions = state.export
        if legacyOutputRetired { exportOptions.outputPath = nil }
        restoringExportFolder = false
        layoutStyle = state.layoutStyle
        var seenSpecs = Set<String>()
        userPrintSpecs = (state.printSpecs ?? []).filter { seenSpecs.insert($0.name).inserted }
        stateSaveTask?.cancel()
        stateDirty = false
    }

    private func scheduleStateSave() {
        stateDirty = true
        stateSaveTask?.cancel()
        stateSaveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self.saveState()
        }
    }

    /// 模板增删是用户主动的，`force` 立即写；退出时只在改过才写。
    private func flushStateSave(force: Bool = false) {
        stateSaveTask?.cancel()
        guard force || stateDirty else { return }
        saveState()
    }

    private func saveState() {
        stateDirty = false
        var state = PersistState()
        state.templates = userTemplates
        state.style = defaultStyle
        state.canvas = defaultCanvas
        state.export = exportOptions
        // 全局这一项只留升级前的值（按场次记的在各场次目录里）。
        state.export.outputPath = legacyOutputPath
        state.outputPathRetired = legacyOutputRetired ? true : nil
        state.layoutStyle = layoutStyle
        state.printSpecs = userPrintSpecs.isEmpty ? nil : userPrintSpecs
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(state).write(to: statePath, options: .atomic)
        } catch {
            lastError = "拼图设置保存失败: \(error.localizedDescription)"
        }
    }
}

// MARK: - 方案（拼图页底下的方案栏；MCP collage_save_variant / collage_open_variant）
//
// 方案栏不跟着 ⌘Z 走：存、覆盖、改名、删都直接生效、不进撤销（删和覆盖在界面上先确认）—— 方案是用来留住几版设计的，
// 不能在往回翻设计的时候被撤掉（以前存方案也压一步撤销：⌘Z 往回翻会把存好的方案一个个撤掉，之后再改一下就永久丢了，
// 存方案还会清掉重做记录）。restore() 换工程时保留现在的方案栏。只有「切到方案」是一步撤销（它改的是这一版的样子）。

extension CollageStore {
    var variants: [CollageVariant] { project.variants }

    /// 和现在一模一样的那几个方案（托盘、方案栏不算，见 CollageProject.sameDesign）；按工程缓存。
    var currentVariantIDs: Set<String> {
        if let cached = derived.currentVariants { return cached }
        let ids = Set(project.variants.filter { $0.project.sameDesign(as: project) }.map(\.id))
        derived.currentVariants = ids
        return ids
    }

    /// 和现在一模一样的第一个方案（按方案栏的顺序）。
    var currentVariantID: String? {
        let ids = currentVariantIDs
        return ids.isEmpty ? nil : project.variants.first { ids.contains($0.id) }?.id
    }

    /// 最近存成 / 切到的那个方案还在，但现在的样子已经和它不一样了（方案栏上标「改过」）。
    var activeVariantModified: Bool {
        guard let id = activeVariantID, project.variants.contains(where: { $0.id == id }) else { return false }
        return !currentVariantIDs.contains(id)
    }

    enum VariantSaveResult {
        case saved(CollageVariant)
        /// 现在这一版和已有的这个方案一模一样：没再存。
        case same(CollageVariant)
        /// 拼图里还没有任何一页。
        case empty
        /// 满了（maxVariants）。
        case full
        /// 还在排版（求解没落地）：存下来的会是落地之前那一版。
        case solving
    }

    /// 把现在这一版存成一个方案（不进撤销）。name 空 = 「方案 N」；最多 40 个字。
    @discardableResult
    func saveVariant(name: String? = nil) -> VariantSaveResult {
        guard !project.pages.isEmpty else {
            setNotice("拼图里还没有任何一页：先排一版再存成方案")
            return .empty
        }
        guard !isSolving else {
            setNotice("还在排版：排好了再存成方案")
            return .solving
        }
        if let id = currentVariantID, let same = project.variants.first(where: { $0.id == id }) {
            activeVariantID = id
            setNotice("现在的拼图就是「\(same.name)」，没再存一份")
            return .same(same)
        }
        guard project.variants.count < Self.maxVariants else {
            setNotice("方案最多 \(Self.maxVariants) 个：先在方案栏里右键删掉几个不要的")
            return .full
        }
        let typed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let variant = CollageVariant(id: newVariantID(), name: typed.isEmpty ? nextVariantName() : String(typed.prefix(40)),
                                     savedAt: Date(), project: project.variantSnapshot)
        project.variants.append(variant)
        activeVariantID = variant.id
        scheduleProjectSave()
        scheduleVariantThumbs()
        setNotice("存成「\(variant.name)」 · 方案栏里点它随时切回来")
        return .saved(variant)
    }

    /// 切到一个方案（一步撤销）：画布、样式、文字、所有页、水印换成它存的样子。托盘照旧是现在的（里面的照片用
    /// 现在这一份），它用到、托盘里已经没有的照片补回去，再按批量页刷新判决、场这些。
    /// 返回补回了几张；nil = 没有这个方案；已经是这一版 = 0、不记撤销。
    @discardableResult
    func openVariant(_ id: String) -> Int? {
        guard let variant = project.variants.first(where: { $0.id == id }) else { return nil }
        guard !variant.project.sameDesign(as: project) else {
            activeVariantID = id
            return 0
        }
        var next = variant.project
        next.variants = project.variants
        let have = Set(project.photos.map(\.id))
        let missing = variant.project.photos.filter { !have.contains($0.id) }
        next.photos = project.photos + missing
        pushUndo()
        restore(next)
        activeVariantID = id
        pageIndex = 0
        albumDropped = []
        if next.mode == .single, let first = next.pages.first {
            let style: LayoutStyle = first.freeform ? .scatter : .grid
            if style != layoutStyle {
                layoutStyle = style
                scheduleStateSave()
            }
        }
        if !missing.isEmpty {
            refreshFromBatch()
            computeHints(for: missing)
        }
        let back = missing.isEmpty ? "" : " · 补回 \(missing.count) 张照片进托盘"
        setNotice("切到「\(variant.name)」\(back) · ⌘Z 回到刚才的拼图")
        return missing.count
    }

    /// 用现在这一版覆盖一个方案（不进撤销；界面上先确认）。现在这一版已经存成别的方案了就不覆盖（不然两个方案一样）。
    func updateVariant(_ id: String) {
        guard !project.pages.isEmpty, !isSolving, currentVariantIDs.isEmpty,
              let i = project.variants.firstIndex(where: { $0.id == id }) else { return }
        project.variants[i].project = project.variantSnapshot
        project.variants[i].savedAt = Date()
        activeVariantID = id
        scheduleProjectSave()
        scheduleVariantThumbs()
        setNotice("「\(project.variants[i].name)」换成了现在的拼图")
    }

    /// 改名（不进撤销）；空的、和原来一样的不改。
    func renameVariant(_ id: String, to name: String) {
        let typed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        guard !typed.isEmpty, let i = project.variants.firstIndex(where: { $0.id == id }),
              project.variants[i].name != typed else { return }
        project.variants[i].name = typed
        scheduleProjectSave()
    }

    /// 删掉一个方案（不进撤销；界面上先确认）。
    func deleteVariant(_ id: String) {
        guard let i = project.variants.firstIndex(where: { $0.id == id }) else { return }
        let name = project.variants[i].name
        project.variants.remove(at: i)
        if activeVariantID == id { activeVariantID = nil }
        scheduleProjectSave()
        scheduleVariantThumbs()
        setNotice("删了「\(name)」")
    }

    /// 给托盘里没有的照片补算路人信息（AI 直接导出存着的方案时：它用到、托盘里已经拿掉的那几张），hintsSettled 等它。
    func prepareHints(for photos: [CollagePhotoRef]) {
        computeHints(for: photos)
    }

    /// 要导出 / 渲染一个方案时用的工程：它存的那一版 + 现在的托盘（和切过去以后一样：托盘里有的照片用现在这一份，
    /// 它用到、托盘里没有的接在后面）。没有照片的页（纯文字）的日期、主图看托盘。
    func variantProject(_ variant: CollageVariant) -> CollageProject {
        var p = variant.project
        let tray = project.photos
        let have = Set(tray.map(\.id))
        p.photos = tray + variant.project.photos.filter { !have.contains($0.id) }
        return p
    }

    /// 下一个默认名：方案 N（N 接着已有的「方案 k」往上数）。
    private func nextVariantName() -> String {
        let numbers = project.variants.compactMap { v -> Int? in
            guard v.name.hasPrefix("方案 ") else { return nil }
            return Int(v.name.dropFirst(3))
        }
        return "方案 \((numbers.max() ?? 0) + 1)"
    }

    /// 8 位小写十六进制，和这一场已有的不重。
    private func newVariantID() -> String {
        var id = ""
        repeat {
            id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        } while project.variants.contains { $0.id == id }
        return id
    }

    /// 方案栏的小图：每个方案第一页。键 = 方案 id + 存的时间（覆盖时才变）：每次编辑都会走到这里，不能每次把三十个
    /// 方案的整份工程哈希一遍。托盘里还有照片没算好路人信息、或者缺照片（移动硬盘没插）渲出来的不记键，路人信息的
    /// 版本变了再试（不是每次编辑都重渲）。按「现在的托盘 + 它存的照片」渲：没有照片的页（纯文字）的日期、主图看托盘。
    func scheduleVariantThumbs() {
        let variants = project.variants
        let live = Set(variants.map(\.id))
        var todo: [(variant: CollageVariant, key: Int)] = []
        for v in variants {
            var h = Hasher()
            h.combine(v.id)
            h.combine(v.savedAt)
            let key = h.finalize()
            guard variantThumbKeys[v.id] != key || thumbs.variants[v.id] == nil else { continue }
            if let tried = variantThumbTried[v.id], tried.key == key, tried.hints == hintsVersion, thumbs.variants[v.id] != nil {
                continue
            }
            todo.append((v, key))
        }
        guard !todo.isEmpty || thumbs.variants.keys.contains(where: { !live.contains($0) }) else { return }
        variantThumbTask?.cancel()
        let hints = self.hints
        let hintsAt = hintsVersion
        let tray = project.photos
        let inTray = Set(tray.map(\.id))
        variantThumbTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let jobs = todo.map(\.variant)
            let rendered = await Task.detached(priority: .utility) { () -> LiveBox<[String: (image: NSImage, complete: Bool)]> in
                var out: [String: (image: NSImage, complete: Bool)] = [:]
                for v in jobs {
                    guard let page = v.project.pages.first else { continue }
                    var p = v.project
                    let own = Set(p.photos.map(\.id))
                    p.photos += tray.filter { !own.contains($0.id) }
                    let scale = min(1, 200 / Double(max(p.canvas.width, p.canvas.height)))
                    var opts = CollageRender.Options(scale: scale)
                    opts.includeBleed = false
                    opts.placeholders = true
                    let report = CollageRender.RenderReport()
                    opts.report = report
                    guard let cg = CollageRender.render(page: page, project: p, hints: hints, options: opts) else { continue }
                    let settled = v.project.usedPhotoIDs.filter(inTray.contains).allSatisfy { hints[$0] != nil }
                    out[v.id] = (NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)),
                                 report.missing.isEmpty && settled)
                }
                return LiveBox(out)
            }.value.value
            guard let self, !Task.isCancelled else { return }
            let still = Set(self.project.variants.map(\.id))
            var images = self.thumbs.variants.filter { still.contains($0.key) }
            var keys = self.variantThumbKeys.filter { still.contains($0.key) }
            var tried = self.variantThumbTried.filter { still.contains($0.key) }
            for item in todo where still.contains(item.variant.id) {
                let r = rendered[item.variant.id]
                if let image = r?.image { images[item.variant.id] = image }
                if r?.complete == true {
                    keys[item.variant.id] = item.key
                    tried[item.variant.id] = nil
                } else {
                    keys[item.variant.id] = nil
                    tried[item.variant.id] = (item.key, hintsAt)
                }
            }
            self.variantThumbKeys = keys
            self.variantThumbTried = tried
            self.thumbs.variants = images
        }
    }
}

/// 后台一串活的取消标记：外面的任务被取消时置上，里面每做完一件看一眼（Task.detached 不跟着外面的任务取消）。
final class CollageCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

// MARK: - 实时桥（DESIGN §9.3、§9.5.1、§10.6「STEP 1 不做了」）：AI 经桥调的几样，界面和命令行都不走这里

extension CollageStore {
    /// 编辑指纹（§9.3 第二轮改）：工程的 JSON（键排序）取 SHA-1 前 12 位，但托盘照片只留按顺序的 id —— 判决、
    /// 亮度、黑白这些后台自己会刷新的字段不算（改判后刷新托盘、路人信息算完都不让 if_digest 失效）。
    /// 再并进「画布上现在是哪一页、是不是在编辑封面」（优化分析 A8，viewDigest）：好几个 AI 工具按「当前页」定位
    /// （collage_replace_photo、collage_set_layout、collage_auto_layout……），AI 读完状态以后用户翻了页，带着旧 if_digest
    /// 的写以前照样通过、改到用户刚翻到的那一页上；现在翻页也让 if_digest 过期（回 stale_digest，什么都没改）。
    /// collage_get_state 的 digest、写工具的 digest_before / digest_after 都用它；externalEdit 的 changed 只看内容
    /// （contentDigest：翻页不算改了拼图）；命令行的 digest op（整个工程，CollageWatermarkCLI.digest）不变。
    var editDigest: String { Self.viewDigest(content: contentDigest, pageIndex: pageIndex, editingCover: editingCover) }

    /// 只看工程内容的那一半（盘上的 collage.json 算出来的也是这个）。
    var contentDigest: String { Self.editDigest(project) }

    /// 内容指纹 + 当前页号 + 是否在编辑封面 → AI 手里的那个 digest（还是 12 位十六进制）。
    nonisolated static func viewDigest(content: String, pageIndex: Int, editingCover: Bool) -> String {
        let text = "\(content)|\(pageIndex)|\(editingCover ? "cover" : "page")"
        return Insecure.SHA1.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12).description
    }

    nonisolated static func editDigest(_ full: CollageProject) -> String {
        // 存 / 删方案不改这一版的样子：不让 AI 手里的 if_digest 因此失效（切到别的方案会改页面，照样变）。编码之前就
        // 拿掉：三十个相册方案每个都是一整份工程，AI 每调一次都要算好几遍指纹。
        var project = full
        project.variants = []
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(project),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return "?" }
        object["photos"] = project.photos.map(\.id)
        object.removeValue(forKey: "variants")
        guard let reduced = MCPJSON.data(object) else { return "?" }
        return Insecure.SHA1.hash(data: reduced).map { String(format: "%02x", $0) }.joined().prefix(12).description
    }

    /// 桥的一个请求 = 恰好一步撤销（§9.5.1）：不并进用户刚才那一下（0.6 s 内的连续调整），用户下一下也不并进来。
    /// body 里同步发生的 pushUndo 只记开头那一步；什么都没变就把空步撤掉（undoPushes 照样 +1，不回退）。
    /// 返回编辑指纹变没变。
    @discardableResult
    func externalEdit(_ body: () -> Void) -> Bool {
        let before = contentDigest
        lastPushCoalesced = false
        lastUndoPush = .distantPast
        asOneUndoStep(body)
        lastPushCoalesced = false
        lastUndoPush = .distantPast
        return contentDigest != before
    }

    /// 成套的结局，连同落地那一刻的撤销计数、深度和提示：在 outcome 回调里当场取。回调恢复 continuation 以后，
    /// 桥那边要等主线程的下一拍才接着跑，这中间用户按的键（改标题、⌘Z）会先落下来；那时再读，就会把用户那一步
    /// 记成 AI 的，之后 app_undo 撤掉的是用户的那一步。
    struct KitLanding {
        let outcome: KitOutcome
        let undoPushes: Int
        let undoDepth: Int
        let notice: String?
    }

    /// 一键成套 / 换封面的桥版本：异步的不包 asOneUndoStep（它们落地时自己记一步，§9.5.1），发起前、落地后各复位一次
    /// 合并状态，等 outcome 回来。
    func externalKit(_ kit: CollageKitID, coverStep: Int = 0, budget: CollageBudgetChange = .keep) async -> KitLanding {
        lastPushCoalesced = false
        lastUndoPush = .distantPast
        let landing = await withCheckedContinuation { (cont: CheckedContinuation<KitLanding, Never>) in
            applyKit(kit, coverStep: coverStep, budget: budget, outcome: { [unowned self] o in
                let now = KitLanding(outcome: o, undoPushes: undoPushes, undoDepth: undoDepth, notice: notice)
                cont.resume(returning: now)
            })
        }
        lastPushCoalesced = false
        lastUndoPush = .distantPast
        return landing
    }

    /// 路人信息算完没有（命令行同名的是 CollageOpsScript.run 里的局部函数，CollageCLI.swift 那份不动）：主线程上
    /// 每 20 ms 看一次 hintsPending，算完回 true，到时间回 false。成套、换封面发起之前等它：不等的话挑封面用的是
    /// 「算到第几张」的路人信息，结果跟着机器快慢变。
    func hintsSettled(timeout: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while hintsPending {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    /// 画布预览没在渲、也没有等着渲的（perf 场景等它落下；暗房开着时攒着的不算 —— 那是有意不渲）。
    var previewIdle: Bool { renderTask == nil && (!renderDirty || darkroom != nil) }

    /// 预览重渲完没有（结果里要带「用户此刻屏幕上的拼图」，§9.4.3 第 12 步）：等后台渲染任务跑完、没有新的脏标记。
    func previewSettled(timeout: Double) async -> Bool {
        // 暗房开着时画布预览是攒着的（setNeedsRender）：实时桥要看预览，现在就渲一张（这一刻的工程，AI 刚写的已经在里面）。
        // 渲着的时候暗房里又拖出来的脏不等：循环渲完这一张就停（startRenderLoop），那些照旧攒着、关暗房补渲。
        if renderDirty {
            if darkroom != nil { renderRequested = true }
            startRenderLoop()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while renderTask != nil || renderRequested || (renderDirty && darkroom == nil) {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    /// AI 设计的版式放进当前页（CollageLayoutSpec；= 套模板，只是版式不从模板库来）：页上的贴纸、手写字、这一页的色调留着；
    /// 散落版、印样换成普通的切分树页。画布多页共用，只有单页能跟着换。newPhotos 里还不在托盘的接到托盘后面，和换版式是
    /// 同一步撤销。fit：先按照片原比例重算比例（AI 没看照片比例时用）。sizesAreShares：比例是 parse 出来的份数，要按真实的缝
    /// 换算（引擎排出来的已经是真实比例，传 false）。
    /// 返回版面动了没有；和现在一模一样（snap 之后）时什么都不碰：选中、备选、页面状态都不变。
    @discardableResult
    func applyDesignedLayout(_ designed: CollageNode, canvas: CollageCanvas? = nil, fit: Bool = false, aspectsFixed: Bool? = nil,
                             sizesAreShares: Bool = true, newPhotos: [CollagePhotoRef] = []) -> Bool {
        let shared = isAlbum || project.pages.count > 1
        let oldCanvas = project.canvas
        let nextCanvas = shared ? oldCanvas : (canvas ?? oldCanvas)
        // 婚礼 fine-art：边距跟着册子尺寸重算（同 setCanvas），别的样式原样
        let adapted = nextCanvas == oldCanvas ? nil : CollageStyleFineArt.adapted(project.style, from: oldCanvas, to: nextCanvas)
        let style = adapted ?? project.style
        let have = Set(project.photos.map(\.id))
        let fresh = newPhotos.filter { !have.contains($0.id) }
        var photos = photoMap
        for p in fresh where photos[p.id] == nil { photos[p.id] = p }
        let onGrid = page.map { !$0.freeform && $0.contactSheet == nil } ?? false
        let exact = sizesAreShares
            ? CollageLayoutSpec.applyGutters(designed, canvas: nextCanvas, style: style, current: onGrid && nextCanvas == oldCanvas ? page?.root : nil)
            : designed
        let ctx = CollageLayout.Context(canvas: nextCanvas, style: style, photos: photos, hints: hints, heroID: nil)
        let root = CollageLayoutSpec.snap(fit ? CollageLayout.refit(exact, context: ctx) : exact, onto: page?.root)
        if onGrid, page?.root == root, nextCanvas == oldCanvas, fresh.isEmpty { return false }
        cancelPendingSolve()
        pushUndo()
        if !fresh.isEmpty { project.photos.append(contentsOf: fresh) }
        project.canvas = nextCanvas
        if adapted != nil { project.style = style }
        var next = page ?? CollagePage(root: root)
        // 散落、印样 → 切分树：贴纸、手写字带过去（同切回网格），自动撒的相纸、胶带不要
        if next.freeform || next.contactSheet != nil {
            next.items = decorationsForGrid(from: next, consumed: consumedSourceItems(next))
        }
        next.root = root
        next.freeform = false
        next.scatter = nil
        next.gridRoot = nil
        next.contactSheet = nil
        next.fixedAspects = aspectsFixed ?? !fit
        setPage(next)
        if adapted != nil { project.pages = CollageStyleFineArt.readable(project.pages, on: nextCanvas) }
        if !isAlbum {
            layoutStyle = .grid
            scheduleStateSave()
        }
        clearAlternatives()
        selection = nil
        selectedItem = nil
        commitEdit()
        if !fresh.isEmpty { computeHints(for: fresh) }
        return true
    }

    /// 引擎排一版（「换一批」的那个求解，桥用）：算出来的切分树，文字格、压字按这一页现在的带过去；不碰工程，落地走
    /// applyDesignedLayout（和进托盘的照片算同一步撤销）。photoIDs 给了就用这几张；否则 count 给了、或这一页没照片：
    /// 从托盘挑（相册里别的跨页用了的不挑）；否则用这一页现在的照片，有锁定的格子就只重排没锁的区域。
    /// nil = 没有能用的照片或者没解出来。
    func engineLayout(photoIDs: [String]?, count: Int?, newPhotos: [CollagePhotoRef]) async -> CollageNode? {
        var map = photoMap
        for p in newPhotos where map[p.id] == nil { map[p.id] = p }
        let startPage = page
        let current = Self.unique(startPage?.photoIDs ?? []).compactMap { map[$0] }
        let samePhotos = photoIDs == nil && count == nil && !current.isEmpty
        var photos: [CollagePhotoRef]
        if let photoIDs {
            photos = Self.unique(photoIDs).compactMap { map[$0] }
        } else if samePhotos {
            photos = current
        } else {
            let elsewhere = Set(usedOnOtherSpreads(project.photos.map(\.id)))
            let pool = project.photos.filter { !elsewhere.contains($0.id) }
            let n = min(count ?? min(pool.count, 12), pool.count)
            photos = await Task.detached(priority: .userInitiated) { CollageSelect.pick(n, from: pool) }.value
        }
        guard !photos.isEmpty else { return nil }
        solveSeed &+= 1
        let seed = solveSeed
        let texts = startPage.map { textCellsForGrid(from: $0) } ?? []
        let avoid = root.map { noteShape($0) } ?? []
        let ctx = CollageLayout.Context(canvas: project.canvas, style: project.style, photos: map, hints: hints, heroID: nil)
        let chosen = photos
        var locked: CollageNode?
        if samePhotos, let page = startPage, !page.freeform, page.root.leaves.contains(where: { $0.locked }) { locked = page.root }
        let results = await Task.detached(priority: .userInitiated) { () -> [CollageLayout.Scored] in
            if let locked {
                return CollageLayout.solveKeepingLocks(current: locked, context: ctx, tries: 6000, keep: 16, seed: seed)
            }
            return CollageLayout.solve(CollageLayout.Request(photos: chosen, textCells: texts, context: ctx, tries: 16000, keep: 18, seed: seed))
        }.value
        let best = CollageLayout.preferringNewShape(results, avoiding: avoid).first
        return best.map { pageFor($0, replacing: startPage).root }
    }

    /// 这几张里已经排在相册别的跨页上、这一页上还没有的（同一张不能出现在两个跨页上；这一页本来就有的不挡，界面拖出来的
    /// 重复读出来要能发回去）；单张拼图不管。
    func usedOnOtherSpreads(_ ids: [String]) -> [String] {
        guard isAlbum else { return [] }
        let here = Set(page?.photoIDs ?? [])
        var elsewhere = Set<String>()
        for (i, p) in project.pages.enumerated() where i != pageIndex { elsewhere.formUnion(p.photoIDs) }
        return ids.filter { elsewhere.contains($0) && !here.contains($0) }
    }

    /// 按名字找模板：先全名、再内置分类名（套这个分类的第一个）、再名字里含这几个字的。
    /// 和 --collage-ops 的 applytpl 同一个规则，照抄 CollageCLI.swift 里 `case "applytpl"` 那三行（那边不动）。
    func template(named name: String) -> CollageTemplate? {
        allTemplates.first(where: { $0.name == name })
            ?? allTemplates.first(where: { $0.builtin && $0.category == name })
            ?? allTemplates.first(where: { $0.name.contains(name) })
    }

    /// 改某一格第 index 个字块的第一行（照 CollageCLI.swift 的 overlaytext op）。格子或字块不在 = false，什么都不动。
    /// 调用方自己包 externalEdit（和标题、刊头一起算一步）。
    @discardableResult
    func setOverlayFirstLine(_ text: String, at path: [Int], index: Int) -> Bool {
        guard let cell = root?.node(at: path)?.cell, cell.overlays.indices.contains(index) else { return false }
        var t = cell.overlays[index].text
        if !t.lines.isEmpty { t.lines[0].text = text }
        updateText(t, target: .overlay(path, cell.photoID, page?.id, index))
        return true
    }

    /// 样式里单独调的几项（collage_set_style；nil = 不动）。
    struct StyleFields {
        var margin: Double?
        var gutter: Double?
        var corner: Double?
        var background: CollageColor?
        var shape: CollageShape?
        var filmGrain: Double?
        var filmHalation: Double?
        var filmExposure: Double?
        var filmWarmth: Double?
        var filmFormat: CollageFilmFormat?
        var isEmpty: Bool {
            margin == nil && gutter == nil && corner == nil && background == nil && shape == nil
                && filmGrain == nil && filmHalation == nil && filmExposure == nil && filmWarmth == nil && filmFormat == nil
        }
    }

    /// 换样式 / 色调 / 强度（照 CollageCLI.swift 的 style、look、strength 三个 op）：预设整套换（不合并），
    /// 色调、强度和单独调的几项在它上面再改。调用方自己包 externalEdit。
    func setStyleParts(preset: String?, look: CollageLook?, strength: Double?, fields: StyleFields = StyleFields()) {
        if let preset { setStyle(CollageStyles.preset(preset), coalesce: false) }
        if look != nil || strength != nil || !fields.isEmpty {
            var st = project.style
            if let look { st.look = look }
            if let strength { st.lookStrength = strength }
            if let margin = fields.margin {
                st.margin = margin
                st.insets = nil   // 四边不一样的边距优先于 margin：单独调外边距 = 四边一样
            }
            if let gutter = fields.gutter { st.gutter = gutter }
            if let corner = fields.corner { st.corner = corner }
            if let background = fields.background {
                st.background = background
                st.backgroundMode = .solid
            }
            if let shape = fields.shape { st.shape = shape }
            if let grain = fields.filmGrain { st.filmGrain = min(1, max(0, grain)) }
            if let halation = fields.filmHalation { st.filmHalation = min(1, max(0, halation)) }
            if let exposure = fields.filmExposure { st.filmExposure = min(2, max(-1, exposure)) }
            if let warmth = fields.filmWarmth { st.filmWarmth = min(1, max(-1, warmth)) }
            if let format = fields.filmFormat { st.filmFormat = format }
            // 明说了颗粒 / 晕光（哪怕是 0）就照给的来，不套起始值。
            setStyle(st, filmDefaults: fields.filmGrain == nil && fields.filmHalation == nil)
        }
    }
}

/// 文字编辑器写回哪里：文字格、照片上的字、自由图层里的字。
enum CollageTextTarget: Hashable {
    /// 路径 + 所在页（相册切了跨页，迟到的提交不认）。
    case cell([Int], UUID?)
    /// 路径 + 那一格当时的照片 + 所在页（换一批后路径上换了照片就不认）+ 第几个字块。
    case overlay([Int], String?, UUID?, Int)
    case item(UUID)
}

/// 自检用（CollageStore.testExportProbe）：导出时每页开始、结束各记一笔，数同时最多几页在渲；delays 里的页开始后先睡
/// 这么多秒，好让完成顺序和页序对不上（并行导出时 files、PDF 页序还得照页序）。后台线程上调，自己加锁。
final class CollageExportProbe: @unchecked Sendable {
    let delays: [Int: Double]
    private let lock = NSLock()
    private var active = 0
    private var peakValue = 0
    private var startedPages: [Int] = []
    private var finishedPages: [Int] = []

    init(delays: [Int: Double] = [:]) { self.delays = delays }

    func begin(_ page: Int) {
        lock.lock()
        active += 1
        peakValue = max(peakValue, active)
        startedPages.append(page)
        lock.unlock()
        if let d = delays[page] { Thread.sleep(forTimeInterval: d) }
    }

    func end(_ page: Int) {
        lock.lock()
        active -= 1
        finishedPages.append(page)
        lock.unlock()
    }

    /// 同时最多几页在渲、开始的页序、写完的页序。
    var snapshot: (peak: Int, started: [Int], finished: [Int]) {
        lock.lock()
        defer { lock.unlock() }
        return (peakValue, startedPages, finishedPages)
    }
}
