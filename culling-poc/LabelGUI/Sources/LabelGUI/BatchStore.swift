import Foundation
import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Verdict for one photo under the current slider thresholds. Recomputed live on
/// every slider move — cheap, because the expensive analysis numbers (sharpness,
/// clip pcts, VLM scores) were produced once by the Python pipeline and cached in
/// the JSON files this reads.
enum Verdict: String, CaseIterable {
    case reject = "废片"
    case usable = "可用"
    case pick = "精选"

    /// ONE place for the verdict palette — it used to be re-declared in four
    /// views. Green/blue/red is the photographer convention; the symbol is the
    /// colour-blind fallback (a red and a green dot look alike to 8% of men).
    var color: Color {
        switch self {
        case .pick: return AppPalette.pick
        case .usable: return AppPalette.usable
        case .reject: return AppPalette.reject
        }
    }

    /// 压在照片上的黑底胶囊里用的（名次旁的星、悬停的改判条）：照片不跟主题变，这里一律是系统的亮绿 / 蓝 / 红。
    /// 转发 OnPhotoPalette（AppTheme.swift，压在照片上的颜色只在那里定一处；以前这里另写了一份同样的值）。
    var onPhotoColor: Color {
        switch self {
        case .pick: return OnPhotoPalette.pick
        case .usable: return OnPhotoPalette.usable
        case .reject: return OnPhotoPalette.reject
        }
    }

    var symbol: String {
        switch self {
        case .pick: return "star.fill"
        case .usable: return "circle.fill"
        case .reject: return "xmark"
        }
    }
}

extension Notification.Name {
    /// Posted after a batch analysis finishes writing fresh manifest/layer JSONs,
    /// so other stores (labeling tab) reload without an app restart.
    static let analysisDidFinish = Notification.Name("cullingAnalysisDidFinish")
}

/// Equatable：网格的一格（BatchView 的 GridCell）按值比，照片的哪样东西变了都要跟着重画。
struct BatchItem: Identifiable, Equatable {
    let id: String
    let previewPath: String
    let rawPath: String
    /// Fast full-res decode source (JPEG of a RAW+JPEG pair, else the file itself).
    let decodePath: String
    let sharpness: Double
    /// 高光 / 暗部裁切里更糟的那个。新结果按主体区域（脸 → 头 + 上半身）算，老结果（analysis_version 1）
    /// 只有整张的，就用整张的。
    let worstClipPct: Double
    /// Engine's absolute-threshold eye call — only a fallback for sessions
    /// analyzed by older builds. Current verdicts come from `dynamicEyeClosed`.
    let eyeClosed: Bool?
    /// Apple FaceCaptureQuality 0-1 (nil when no face) — learned "how well was
    /// this face captured", robust to content differences that fool Laplacian.
    let faceQuality: Double?
    /// Subject-sized faces in frame (background bystanders excluded).
    let faceCount: Int
    /// Primary face bbox [x0, y0, x1, y1] normalized top-left, for image overlays.
    let faceBbox: [Double]?
    /// Primary face's unpadded area fraction — 景别 signal for quality thresholds.
    let faceAreaPct: Double?
    /// Every subject face (bbox + eye state + raw EAR + area). eyeClosed here is
    /// REWRITTEN by applyThresholds with the burst-relative decision so the
    /// face-crop strip badges agree with the verdict.
    var faces: [FaceInfo]
    let burstGroup: Int
    let expressionScore: Int?
    let vlmReject: Bool
    let vlmCompositionIssues: [String]
    let vlmReason: String?
    /// Appeal-court verdicts (nil = that charge was never re-examined).
    let appealClosedEyes: Bool?
    let appealSubjectSharp: Bool?
    let appealIntentionalExposure: Bool?
    let appealReason: String?
    /// 拍摄时间，已经加上这台机身的对时偏移（`clockOffset`，没对过 = EXIF 原值）。章节、场、
    /// 按拍摄时间排序、时间轴都用它 —— 两台机器的钟差几分钟，混在一起的顺序才对得上。
    var captureTime: Date?
    /// 这台机身对时加的秒数（captureTime 里已经含着它）。换偏移时先减掉旧的再加新的。
    var clockOffset = 0
    let exif: ExifMeta?
    let horizonDeg: Double?
    /// Time-gap chapter (仪式/晚宴/外景...) — a >15min shooting pause starts a new one.
    var chapter: Int = 0
    /// 机身型号（EXIF Model）。导出文件名的 {相机} 用它；分「场」按下面的 `body`。
    var camera: String?
    /// 机身序列号（nil / "" = 没有）。两台同型号机身（主摄副摄都用 X-T50）只能靠它分开。
    var bodySerial: String?
    /// 机身 key（CameraBody.keys：型号，同型号有两台时带序列号）。双机位婚礼两台机器同一秒
    /// 各拍一张，是两个角度不是重复 —— 「场」必须按机身分开切，对时偏移也按它存。
    var body = ""
    /// 「场」(take)：连续按快门的一串，间隔超过 takeGapSec 就换一场。
    ///
    /// 和 `burstGroup` 是两个不同的东西，不要混用：
    /// - `burstGroup`（引擎算的，2s + phash 汉明≤10）= **近似重复**，几乎同一张。
    ///   组内相对闭眼基线、人脸质量对比、自动「只留最佳」都挂在它上面，动它会
    ///   静默改掉所有历史场次的判决，所以它不动。
    /// - `take`（这里，纯拍摄时间 + 机身）= **一场**，人在动、表情在变的那种重复。
    ///   堆栈网格、只看待处理、保留选中·其余废片、检视器同组条都用它。
    ///
    /// 为什么不能用 phash 划场：64 位 DCT phash 在无关图像之间的期望汉明距离是 32，
    /// 而实测同一场里相邻两张就能跑到 18-36（`photot`：时间窗内 10 对相邻照片，
    /// 6 对被 phash 拦掉）。判别力恰好在"重复"这个区间饱和，划不动场。
    var take: Int = 0
    var verdict: Verdict = .usable
    var rejectReasons: [String] = []
    /// Charges the VLM appeal cleared this photo of ("虚焦"/"闭眼"/"曝光裁切"/"欠曝"/"过曝") —
    /// shown as the 平反 badge so the photographer sees WHY it walked.
    var vlmRescued: [String] = []
    /// Burst-relative eye decision computed by applyThresholds (nil = no
    /// judgment: no usable face, or all faces too small to read reliably).
    var dynamicEyeClosed: Bool?
    /// Position in the manifest (folder listing order) — the 文件名 sort key.
    var order: Int = 0
    /// JPEG 截断（读卡出错、拷贝中断，解出来缺的那截是灰的）：带「文件损坏」判废片，复审也不送。
    var fileCorrupt = false
    /// RAW 配的 JPG / HEIF 坏了、这张是从 RAW 解的：坏的那个文件在哪（移废片时跟着 RAW 走）。nil = 没有这回事。
    var brokenPairPath: String? = nil
    /// 欠曝 / 过曝的依据（0–255 亮度）：主体脸的中位数（没有脸 = nil），整张的中位数和 p99。
    /// 老版本分析的全是 nil = 不判。
    var faceLuma: Double?
    var frameLuma: Double?
    var frameLumaP99: Double?
    /// 拍摄时间的小数秒（layer1 的 capture_subsec）：captureTime 只到整秒，同一秒连拍的先后看它。没有 = nil。
    var captureSubsec: Double?
    /// 锐度量的哪块（layer1 的 sharpness_scope：eyes / mouth / face / subject / whole，老结果 features 或 nil）。
    /// 近似重复组里只在同一种口径之间比谁更清楚（BatchStore.softerInBurst）。
    var sharpnessScope: String?
    /// 对焦（判「虚焦」用）：layer1 的 focus_ratio × BatchStore.focusScale，清楚的约 80–110，和「对焦下限」滑杆同一把尺。
    /// 老版本分析的没有 = nil，判决和直方图按锐度折算（BatchStore.focusValue）。sharpness 照旧管排序、近似重复组里比谁更清楚。
    var focus: Double? = nil

    /// 老版本分析的 RAW+JPG、按坏掉的那张 JPG 判了「文件损坏」：RAW 从没看过，移废片不能把它带走（重新分析就改从 RAW 看）。
    var judgedFromBrokenPair: Bool { fileCorrupt && ImageLoader.isRawPair(raw: rawPath, decode: decodePath) }
    /// Below the safety-shutter rule — motion blur likely; info badge, not a reject.
    var slowShutter: Bool { exif?.slowShutter ?? false }
    /// Noticeably tilted horizon; info badge, not a reject (Vision guesses on
    /// horizon-less scenes).
    var tilted: Bool { horizonDeg.map { abs($0) > 3.0 } ?? false }
}

/// Shared mutable slot so the UI can terminate a Python subprocess started from a
/// detached task.
final class ProcessBox: @unchecked Sendable {
    private var process: Process?
    private var terminatedByUs = false
    private let lock = NSLock()
    func set(_ p: Process?) {
        lock.lock(); defer { lock.unlock() }
        process = p
        // 进程还没起来就点了取消 / 退出（runVLMOnSurvivors 先花最多 2 s 探 Ollama、写清单）：起来马上停，
        // 不然这次取消落空，整批照样跑下去。
        if p != nil, terminatedByUs, let child = signalLeader() {
            DispatchQueue.global(qos: .utility).async { _ = SubprocessGroup.reap(child: child.pid, group: child.group) }
        }
    }
    /// 取消：只给 uv 发 SIGTERM（见 signalLeader），后台再看着整组退干净（SubprocessGroup.reap）。
    func terminate() {
        lock.lock()
        terminatedByUs = true
        let child = signalLeader()
        lock.unlock()
        guard let child else { return }
        DispatchQueue.global(qos: .utility).async { _ = SubprocessGroup.reap(child: child.pid, group: child.group) }
    }
    /// 用户点了“取消”吗？terminate() 让退出码非 0，不加区分就会把用户主动取消
    /// 报成“VLM 分析失败 (服务在跑吗?)”。
    var wasCancelled: Bool { lock.lock(); defer { lock.unlock() }; return terminatedByUs }
    func resetCancellation() { lock.lock(); terminatedByUs = false; lock.unlock() }

    /// 退出时（审查 S05b）：和取消同一个信号，返回 uv 的 pid 和进程组号（没在跑 = nil），调用方同步等它们退、没退的补刀
    /// （SubprocessGroup.reap）。
    func terminateForQuit() -> (pid: pid_t, group: pid_t)? {
        lock.lock(); defer { lock.unlock() }
        terminatedByUs = true
        return signalLeader()
    }

    /// 只给 uv 自己发 SIGTERM（kill(pid)），uv 转给 python 一次，layer2 的 on_sigterm 落盘后 os._exit。不用
    /// Process.terminate()：macOS 上它是整组发（子进程自己当组长，python 在同一组），python 直接收一次、uv 再转一次，
    /// 第二次嵌套进 on_sigterm 正好打断第一次的落盘 —— 照 layer2 的写法实测 8 次 0 次落完，只给 uv 发 8 次全落完。
    /// 调用方持锁。返回 uv 的 pid、组号。
    private func signalLeader() -> (pid: pid_t, group: pid_t)? {
        guard let process, process.isRunning else { return nil }
        let pid = process.processIdentifier
        guard pid > 1 else { return nil }
        let group = getpgid(pid)
        kill(pid, SIGTERM)
        return (pid, group)
    }
}

/// 后台线程持续收集子进程 stderr。必须边跑边收：只在进程退出后才读的话，
/// layer2.py 的 tqdm 进度条会写满 16-64KB 的管道缓冲区，Python 卡在 write、
/// 我们卡在 waitUntilExit，界面永远停在“VLM 分析中”。
final class OutputCollector: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(chunk)
        // 只有末尾会展示给用户，别让刷屏的 traceback 撑大内存。
        if data.count > 64_000 { data.removeFirst(data.count - 64_000) }
    }
    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

@MainActor
final class BatchStore: ObservableObject {
    @Published var photoDir: URL?
    @Published var items: [BatchItem] = [] { didSet { itemsRevision &+= 1 } }
    /// items 被整份换过几回。改判的局部重算（applyOverrideChange）拿它确认 derived 里的下标还指着现在这份 items。
    private var itemsRevision = 0
    @Published var isRunning = false
    /// isRunning 里具体是哪两种（存储卡确认框据此决定：分析可以「停下并导入」，另一张卡在导就等它）。
    /// 只有 runAnalysis 写（离屏快照 --card-ui --running 也写，假装在分析）。
    @Published var analyzing = false
    @Published var importing = false
    /// 存储卡导入出的问题（有文件没导进来、卡上有读不出来的地方）：「先别格式化存储卡」这句话不能被
    /// 随后的切场次、分析清掉（lastError 会被清 —— 审查发现），单独放、用户自己点掉才没。
    @Published var importNotice: String?
    /// 导完、还没打开的那批（BatchView 闲着就马上打开；正在挑片 / 审片就留一条横幅等用户点）。
    @Published var finishedImport: CardImporter.FinishedImport?
    /// 还在排队等着导的卡（CardImportCenter 维护）：有排队的，导完这张先不打开、不分析，等最后一张导完再一起。
    @Published var queuedCardImports = 0 {
        didSet {
            // 排队的没了：轮到后台导视频。下一拍再看 —— 排队的那张可能正要开始导（先出队、再开始）。
            if queuedCardImports == 0, oldValue != 0 { DispatchQueue.main.async { [weak self] in self?.videoLane.pump() } }
        }
    }
    /// 视频在后台导（CardImportJobs.swift）：照片导完就放开界面，视频自己一条进度。
    private(set) lazy var videoLane = VideoImportLane(store: self)
    /// 后台导视频导到百分之几（5% 一档，页签上用）；没在导 = nil。
    @Published var videoPercent: Int?
    /// 导完、没出问题的卡（横幅：核对过了、可以格式化、推出存储卡）。
    @Published var cardsDone: [CardImporter.CardDone] = []
    /// 推出存储卡：自检里换成假的。
    var cardEjector: @Sendable (URL) -> String? = CardEjector.eject
    /// 正在导的那张卡（CardImportCenter 据此不再为同一张卡弹确认框）。
    @Published var importingSource: URL?
    /// 每导完（或导失败）一张加一：BatchView 按这个时刻决定要不要打开 finishedImport。不按 isRunning 落下来
    /// 判断 —— 用户自己跑完一次分析也会落下来，那时候把他拽去导入的文件夹就莫名其妙了。
    @Published var importCompletions = 0
    @Published var progressText = ""
    /// 0...1 while a long task reports progress; nil hides the bar.
    @Published var progressFraction: Double?
    /// 一设上就记进状态栏提示的历史和持久日志（ErrorHistory，审查 D03）；本身照旧是 String?（实时桥 app_says 读它）。
    @Published var lastError: String? { didSet { ErrorHistory.shared.record(lastError, source: .batch) } }
    /// nil = show everything; otherwise only the chosen verdict group.
    @Published var verdictFilter: Verdict?
    /// When set, the 废片 section shows only rejects carrying this reason —
    /// "audit every 闭眼 kill in one pass" instead of hunting badges.
    @Published var reasonFilter: String?
    /// 时间轴「只看这一章」（ChapterSegment.chapter；nil = 全部章节）。只管网格显示和连拍挑选的范围，
    /// 不碰判决、不碰导出。换场次清掉。
    @Published var chapterFilter: Int?

    /// 生效中的「只看这一章」：那一章已经不在了（重新分析后章节变了、单章拍摄没有时间轴）就当没有，
    /// 不然网格会莫名其妙一张都不剩。
    var activeChapterFilter: Int? {
        guard let f = chapterFilter, chapterSegments.contains(where: { $0.chapter == f }) else { return nil }
        return f
    }
    /// 网格多选的「拼图」：把这几张的 id 交给拼图 tab（ContentView 收到后切过去、清空）。
    /// 网格选中状态是 BatchView 私有的，只能这样递过去。
    @Published var collageRequest: [String]?
    /// 网格多选的「进托盘」：只带进拼图托盘、不排版（筛「客户选中」⌘A 之后做相册用：拼图 (N) 会把 N 张排进一页）。
    @Published var collageTrayRequest: [String]?
    /// AI 的「在 app 里定位照片」（cull_show_photos，DESIGN §9.3）：反过来的那一条 —— 网格选中是 BatchView 私有的，
    /// 桥只能把要选的 id 递过去。BatchView 消费（选中、焦点、滚过去）以后置回 nil；用户停在别的 tab 时，等批量页
    /// 下次出现再消费。只改视图状态：不进撤销、不改筛选、不开检视器，也不会把 app 拉到前台。
    @Published var viewRequest: ViewRequest?
    /// BatchView 消费 viewRequest 以后回报的结果（桥读：选中了哪些、哪些被筛选藏起来了）。不发布。
    var viewApplied: ViewApplied?
    /// AI 改判 / 撤销改判以后批量页的一句提示（§9.4.3 第 11 步，桥写，10 s 后桥自己清掉；BatchView 的状态栏显示）。
    @Published var externalNotice: String?
    /// 批量页此刻开着哪些「一直忙」的东西（BatchView 写，桥读，§9.6b）。不发布：界面不跟着它重画。
    var liveUI = LiveUIFlags()

    struct ViewRequest: Equatable {
        let token: UUID
        /// 发请求时的场次 key：消费时场次换了就不认。
        let session: String
        let ids: [String]
        /// true = 选中这些（焦点落到第一张）；false = 只把焦点移到第一张。
        let select: Bool
    }

    struct ViewApplied {
        let token: UUID
        let selected: [String]
        let focus: String?
        /// 被当前筛选（只看废片、只看某章、客户选中……）藏起来的。
        let hidden: [String]
    }

    /// busyWithPhotos 拆成三样（§9.6b 第二轮改）：审片 / 检视器开着不挡改判，只挡切场次和定位照片。
    struct LiveUIFlags: Equatable {
        /// 确认框、导出框、选文件夹、对时面板、导入客户选择这类 sheet。
        var sheet = false
        /// 连拍挑选开着（它有自己的撤销记录）。
        var pick = false
        /// 审片模式或检视器开着。
        var viewing = false
    }
    /// Show only photos within ±15% of an active threshold — the ones on the
    /// knife's edge, worth eyeballing after a slider change. Runtime hedge for
    /// thresholds that were never calibrated against real bad photos.
    @Published var borderlineFilter = false
    /// Photographer's final say: id → forced verdict, wins over every threshold.
    /// Persisted so re-opening the app keeps manual decisions.
    @Published private(set) var overrides: [String: Verdict] = [:]
    /// 「接受推荐」（全部 / 本章）写进 overrides 的那些：得钉住（不然砍完对手的精选会掉回可用、
    /// 待处理的场永远定不下来），但那是算法的结果，不是你改的 —— ✋、「人工改判 N」、复盘统计
    /// （阈值建议、滑杆漏掉）都不算它们。你之后亲手改过的那张就从这里拿掉。存 accepted.json。
    /// 不单独发布：每次改它后面都跟着 applyThresholds（items / derived 会刷新界面）。
    private(set) var acceptedIDs: Set<String> = []

    /// 这张的判决是你亲手改的（不是「接受推荐」钉住的）。
    func isManual(_ id: String) -> Bool { overrides[id] != nil && !acceptedIDs.contains(id) }

    /// AI 经实时桥（cull_set_verdicts）改的判决的出处：id → 哪一次、哪个工具、什么时候、改之前、AI 判的。判决照样钉住、照样
    /// isManual（✋、「人工改判 N」、拼图挑片都不变），只是阈值建议、「滑杆漏掉」不拿它们当你纠错的样本，状态栏「人工改判 N
    /// （其中 AI M）」和 MCP 行的 changed_by 分得出来。你之后亲手改过（改判、定案、接受推荐）就拿掉。存 ai_overrides.json。
    private(set) var aiOverrides: [String: AIOverride] = [:]

    struct AIOverride: Codable, Equatable {
        let opID: String
        let tool: String
        let at: Date
        /// AI 第一次动这张之前的判决（Verdict.rawValue；nil = 自动判的）。AI 改了好几次也留最早那次之前的。
        let previous: String?
        /// AI 判的（Verdict.rawValue）。读回来时和 overrides 里的对不上 = 之后被别的（老版本 app）改过，丢掉。
        let aiVerdict: String

        enum CodingKeys: String, CodingKey {
            case opID = "op_id", tool, at, previous, aiVerdict = "ai_verdict"
        }

        /// previous 是 nil（原来是自动判的）也写出来（null），不省掉这个键。
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(opID, forKey: .opID)
            try c.encode(tool, forKey: .tool)
            try c.encode(at, forKey: .at)
            try c.encode(previous, forKey: .previous)
            try c.encode(aiVerdict, forKey: .aiVerdict)
        }
    }

    /// 这张现在的判决是 AI 改的（有出处、还是人工改判）。
    func aiOverride(_ id: String) -> AIOverride? { isManual(id) ? aiOverrides[id] : nil }

    /// 客户选中（「导入客户选择…」：客户在确认表里点的、微信里回的文件名 / 编号）。和判决是两回事：
    /// 不改判决、不进 overrides，只多一个标记 —— 缩略图上的紫心、「只看客户选中」、XMP 紫色标。
    /// 存 client_picks.json。改它的地方都压撤销记录（和改判同一条 ⌘Z）。
    @Published private(set) var clientPicks: Set<String> = []
    /// 「只看客户选中」：和判决筛选叠加；复制文件名 / 复制原片没选中照片时就按它定范围。换场次清掉。
    @Published var clientPickFilter = false
    /// 客户在确认表上给照片写的备注（修图要求：「去路人」「瘦脸」），照片 id → 原话。导入客户选择时和客户选中一起进来、
    /// 同一步 ⌘Z；存 client_notes.json。复制原片时写成「精修要求.csv」。不写进 XMP（dc:description 放的是判决理由）。
    @Published private(set) var clientNotes: [String: String] = [:]

    // Slider thresholds. Focus below → reject (虚焦); worst clip pct above → reject;
    // face quality below → reject (0 disables; only applies to photos with a face).
    // 对焦下限量的是清晰比（focus_ratio × focusScale，Metrics.focusRatio），不是锐度（Tenengrad）：锐度跟亮度、景别、
    // 分辨率走，绝对线分不开糊和清楚（优化分析 2026-11-18 VQ-02）。锐度照旧管排序和近似重复组里比谁更清楚。
    @Published var focusThreshold: Double = 60 { didSet { onThresholdEdited() } }
    @Published var exposureThreshold: Double = 0.15 { didSet { onThresholdEdited() } }
    @Published var faceQualityThreshold: Double = 0 { didSet { onThresholdEdited() } }

    /// 「同一场最大间隔」。超过这个间隔就算换了一场。
    ///
    /// 做成滑杆而不是写死常数，是因为它量的是**摄影师的按快门节奏**，不是画质
    /// 严格度：宴会厅抓拍和影棚摆拍差一个数量级，而且 `photot`（21 张、单场）
    /// 这点数据不足以支撑任何一个"科学的"固定值。所以给默认值 + 实时组数反馈，
    /// 让用户自己拧。也正因为是节奏不是严格度，它不进 CullPreset。
    /// 每章节最少保留几张（0 = 只在全灭时警告，即以前的行为）。Aftershoot 的
    /// "每场景最少选 N"；对我们来说是 coverage protection 的可调版本：仪式只留了
    /// 2 张不是废片多，是交付事故。
    @Published var minKeepersPerChapter: Int =
        UserDefaults.standard.integer(forKey: "batch.minKeepersPerChapter") {
        didSet {
            // 无头（命令行、测试宿主）只改内存：设置域和用户界面共用（从 .app 里跑就是用户真实的那份）。
            if !AppRuntime.headless { UserDefaults.standard.set(minKeepersPerChapter, forKey: "batch.minKeepersPerChapter") }
            applyThresholds()
        }
    }

    nonisolated static let defaultTakeGapSec: Double = 8
    @Published var takeGapSec: Double = defaultTakeGapSec { didSet { onTakeGapEdited() } }

    /// 连拍去重：开启后每个连拍组只留下最佳的那张，组内其余**未被人工改判**的照片
    /// 自动带上「连拍重复」理由淘汰。这是规则式的（不写进 overrides），关掉开关
    /// 整组立刻全部回来——和手动的「保留选中·其余废片」正好互补，后者是永久的。
    /// 默认关：老场次重新打开时废片数不该无声无息地翻倍。
    ///
    /// 按场次存（thresholds.json 的 rejectBurstDuplicates，审查 S20a）：以前是全局的 UserDefaults，在一场里拨一下，
    /// 别的场次下次打开时没定完的近似重复组就被重新判（精选掉成可用、写过 XMP 的冒出「待更新」）。现在拨开关只改这一场，
    /// 连同阈值一起写进这一场和数据目录里「上次用的」那份（新场次照它打底）；**不再写 UserDefaults**：
    /// batch.rejectBurstDuplicates 冻在升级前的值，只给还没有这个键的老场次回落用（见 loadThresholds），
    /// 不然在新场次拨一下，还没打开过的老场次第一次打开时照样跟着变。
    @Published var rejectBurstDuplicates: Bool = BatchStore.globalRejectBurstDuplicates {
        didSet {
            guard !batchingThresholds else { return }
            // 命令行钉着（--verdicts --dedupe）时只在内存里：这一场存的值不动
            if AppRuntime.pinnedRejectBurstDuplicates == nil { sessionRejectBurstDuplicates = rejectBurstDuplicates }
            applyThresholds()
            scheduleThresholdSave()
        }
    }

    /// 升级前那个全局开关（UserDefaults 的 batch.rejectBurstDuplicates）：没存这个键的老场次回落到它、新场次没有「上次用的」时
    /// 照它打底。界面不再写它。无头入口钉在 argument domain 里（AppRuntime.pinBatchSettings），读到的是钉的值。
    nonisolated static var globalRejectBurstDuplicates: Bool {
        UserDefaults.standard.bool(forKey: "batch.rejectBurstDuplicates")
    }

    /// 这一场 thresholds.json 里该写的去重开关：nil = 文件里没有这个键（老场次、还没回落写回），写的时候照样不写这个键。
    /// 和 rejectBurstDuplicates 分开记，是因为命令行钉的值只在内存里，不能顺着拖滑杆、--gap 写进这一场。
    private var sessionRejectBurstDuplicates: Bool?

    /// 老场次（thresholds.json 里没有去重这个键）第一次打开时，把回落到的全局值写回这一场，以后就按它、不再跟着全局走。
    /// 无头入口不写：它们读到的全局值是钉在内存里的（默认关），不是用户界面里的那个，写回去就把老场次冻成了错的值。
    /// --persist-selftest 打开它来验界面那条路。
    var writesBackLegacyDedupe = !AppRuntime.headless

    // MARK: Threshold persistence (per shoot, plus a "last used" default)

    /// Thresholds are a per-shoot decision (a dim banquet needs a looser
    /// sharpness line than a studio day), so they live in the session dir and
    /// come back with it. They used to reset to the defaults on every launch:
    /// yesterday's 废片 count was different this morning and nobody knew why.
    struct ThresholdState: Codable {
        /// 旧刻度（锐度 Tenengrad）的虚焦线。新版本照样写（= 对焦线按 legacySharpness 折回去），给退回旧版本的人用；
        /// 读的时候只有没有 focus 键的老文件才看它（按档迁移，见 resolvedFocus）。
        var sharpness: Double
        /// 对焦下限（新刻度，focus_ratio × focusScale）。老的 thresholds.json 没有这个键。
        var focus: Double? = nil
        var exposure: Double
        var faceQuality: Double
        /// 可选：老的 thresholds.json 没有这个键，解码后回落到默认值。
        var takeGap: Double?
        /// 「近似重复只留最佳」（按场次存，审查 S20a）。可选：老的 thresholds.json 没有这个键，打开时回落到升级前的全局开关并写回
        /// 这一场（loadThresholds）。只保得住升级那天看到的判决，保不住当初写 XMP 时用的那个值。
        var rejectBurstDuplicates: Bool?

        /// 这一份的对焦下限：有 focus 键就用它（夹进滑杆范围）；只有旧的 sharpness（升级前存的）就按档迁移 ——
        /// 旧值正好是某一档（宽松 25 / 标准 45 / 严格 60）→ 新刻度的那一档（45 / 60 / 70），落在两档之间 → 新刻度两档之间
        /// 同样的位置（legacyFocus，分段线性、严格单调）。旧数不直接当新刻度用；手改出来的离谱值（1e19、负数）夹到滑杆两头，
        /// 不崩（审查 EC-04）。同一个映射也用在老结果的每张照片上（focusValue），所以没重新分析的老场次虚焦判决逐张不变。
        var resolvedFocus: Double {
            if let focus, focus.isFinite { return BatchStore.clampFocus(focus) }
            return BatchStore.clampFocus(BatchStore.legacyFocus(fromSharpness: sharpness))
        }

        /// 另外三条线读进来也夹到滑杆范围（审查 EC-04）：手改成 1e19 的「同一场最大间隔」以前在显示时 Int(...) 崩 ——
        /// 启动时重开最近一场，就是每次启动都崩；--verdicts 也崩。滑杆、阈值建议写不出范围外的数（范围从第一版起没变过），
        /// 所以夹住不改任何 app 自己写的值。非有限的（JSONDecoder 本来就拒收 NaN / Infinity，这里只是兜底）给「标准」那一份。
        var resolvedExposure: Double { BatchStore.clampThreshold(exposure, to: BatchStore.exposureRange, fallback: 0.15) }
        var resolvedFaceQuality: Double {
            BatchStore.clampThreshold(faceQuality, to: BatchStore.faceQualityRange, fallback: CullPreset.standard.thresholds.2)
        }
        /// 没存这个键 = 默认 8 秒（和以前一样）。
        var resolvedTakeGap: Double {
            BatchStore.clampThreshold(takeGap ?? BatchStore.defaultTakeGapSec, to: BatchStore.takeGapRange,
                                      fallback: BatchStore.defaultTakeGapSec)
        }

        init(focus: Double, exposure: Double, faceQuality: Double, takeGap: Double?,
             rejectBurstDuplicates: Bool? = nil) {
            self.sharpness = BatchStore.legacySharpness(fromFocus: focus)
            self.focus = focus
            self.exposure = exposure
            self.faceQuality = faceQuality
            self.takeGap = takeGap
            self.rejectBurstDuplicates = rejectBurstDuplicates
        }
    }

    private var thresholdSaveTask: Task<Void, Never>?
    /// Set while a preset/session load assigns all three at once, so the
    /// didSet chain recomputes and saves once instead of three times.
    private var batchingThresholds = false

    private func thresholdsPath(in dir: URL) -> URL { dir.appendingPathComponent("thresholds.json") }

    nonisolated private static func readThresholds(_ dir: URL) -> ThresholdState? {
        (try? Data(contentsOf: dir.appendingPathComponent("thresholds.json")))
            .flatMap { try? JSONDecoder().decode(ThresholdState.self, from: $0) }
    }

    /// 什么都没设过时的默认 = 「标准」预设（以前是 45/0.15/0，不属于任何预设：第一次打开就显示「自定义」，
    /// 连拍组内的人脸质量比较也不跑）。
    nonisolated static let freshThresholds = ThresholdState(focus: CullPreset.standard.thresholds.0, exposure: 0.15,
                                                            faceQuality: 0.30, takeGap: nil)
    /// 升级前的默认值（锐度 45 / 0.15 / 0；锐度 45 按档迁移 = 对焦 60）。已经分析过、但从没存过阈值的老场次按它来，判决不因为升级悄悄变。
    nonisolated static let legacyThresholds = ThresholdState(focus: CullPreset.standard.thresholds.0, exposure: 0.15,
                                                             faceQuality: 0, takeGap: nil)

    /// 这一场的阈值。场次目录里还没有 thresholds.json 时当场定一份写进去，以后就按它（不再每次猜）：
    /// 上次用的那份（数据目录里的）优先，和以前一样给新场次打底；没有的话，已经有分析结果的老场次用升级前
    /// 的默认值，全新的场次用「标准」。命令行 --analyze 不经过 BatchStore，分析前也先调它，和界面一致。
    @discardableResult
    nonisolated static func sessionThresholds(sessionDir: URL, dataDir: URL) -> ThresholdState {
        sessionThresholdsChecked(sessionDir: sessionDir, dataDir: dataDir).state
    }

    /// 同上，另外报一句这一场的 thresholds.json 出了什么事（nil = 没事）。以前解不开就悄悄换成「上次用的」并写回去，
    /// 这一场的自动判决跟着变、原件也没了（审查 S02）：现在解不开的先挪成 thresholds.corrupt-<时间>.json，再照原来的
    /// 回落顺序定一份；读不出来、挪不开的照样回落，但不写回去。
    nonisolated static func sessionThresholdsChecked(sessionDir: URL, dataDir: URL) -> (state: ThresholdState, notice: String?) {
        let ownURL = sessionDir.appendingPathComponent("thresholds.json")
        var problem: String?
        var writable = true
        switch SessionFiles.read(ThresholdState.self, at: ownURL) {
        case .ok(let own): return (own, nil)
        case .missing: break
        case .corrupt(let moved?):
            problem = "阈值文件 thresholds.json 解不开（被手改过或写坏了），原件已挪成 \(moved.lastPathComponent)"
        case .corrupt(nil):
            problem = "阈值文件 thresholds.json 解不开、也挪不开（先不写回去）"
            writable = false
        case .unreadable(let why):
            problem = "阈值文件 thresholds.json 读不出来（\(why)，先不写回去）"
            writable = false
        }
        let fm = FileManager.default
        let analyzed = ["layer1_results.json", "manifest.json"].contains {
            fm.fileExists(atPath: sessionDir.appendingPathComponent($0).path)
        }
        let lastUsed = readThresholds(dataDir)
        var state = lastUsed ?? (analyzed ? legacyThresholds : freshThresholds)
        // 去重开关：全新的场次照「上次用的」；已经分析过的老场次不跟「上次用的」走（那是升级以后别的场次拨的），
        // 留空，打开时回落到升级前的全局开关（loadThresholds），和它一直看到的判决一样。
        if analyzed { state.rejectBurstDuplicates = nil }
        if writable, let data = try? JSONEncoder().encode(state) {
            SessionFiles.writeLogged(data, to: ownURL)
        }
        guard let problem else { return (state, nil) }
        let fallback = lastUsed != nil ? "上次用的阈值" : (analyzed ? "升级前的默认阈值" : "「标准」预设")
        return (state, problem + "，这一场先按\(fallback)判：判决可能和上次不一样，看一眼右侧的滑杆")
    }

    private func loadThresholds() {
        // 没开文件夹（sessions/default）不落盘，和 scheduleThresholdSave 一样。
        let state: ThresholdState
        var fileIsSound = false
        if photoDir != nil {
            let checked = Self.sessionThresholdsChecked(sessionDir: sessionDir, dataDir: dataDir)
            state = checked.state
            fileIsSound = checked.notice == nil
            if let notice = checked.notice { addDataNotice(sessionLabel + notice) }
        } else {
            state = Self.readThresholds(dataDir) ?? Self.freshThresholds
        }
        // 去重开关按场次（审查 S20a）：这一场存的优先；没存（老场次）回落到全局开关 —— 读 UserDefaults，
        // 不用内存里上一场的值，不然从开着的那场切过来，老场次就跟着上一场变了。
        let globalDedupe = Self.globalRejectBurstDuplicates
        sessionRejectBurstDuplicates = state.rejectBurstDuplicates
        if state.rejectBurstDuplicates == nil, photoDir != nil, fileIsSound, writesBackLegacyDedupe {
            // 只写这一场那份（不经 scheduleThresholdSave：打开老场次不算「用过」，数据目录里「上次用的」不动）
            var migrated = state
            migrated.rejectBurstDuplicates = globalDedupe
            if let data = try? JSONEncoder().encode(migrated),
               SessionFiles.writeLogged(data, to: thresholdsPath(in: sessionDir)) {
                sessionRejectBurstDuplicates = globalDedupe
            }
        }
        let storedDedupe: Bool = sessionRejectBurstDuplicates ?? globalDedupe
        batchingThresholds = true
        // 老文件只有旧刻度的 sharpness：按档迁移成对焦线，只在内存里（打开不算改：这一场的 thresholds.json 下次拖滑杆才写）
        focusThreshold = state.resolvedFocus
        exposureThreshold = state.resolvedExposure
        faceQualityThreshold = state.resolvedFaceQuality
        takeGapSec = state.resolvedTakeGap
        // 命令行钉的（--verdicts --dedupe）盖过这一场存的，只在内存里
        rejectBurstDuplicates = AppRuntime.pinnedRejectBurstDuplicates ?? storedDedupe
        batchingThresholds = false
    }

    /// Debounced: a slider drag fires once per pixel. Writes the session copy
    /// and the app-wide "last used" copy that seeds brand-new shoots.
    /// 去重开关写的是这一场存的那个（sessionRejectBurstDuplicates）：命令行钉的值不落盘，老场次没回落写回时照样不写这个键。
    private func scheduleThresholdSave() {
        thresholdSaveTask?.cancel()
        let state = ThresholdState(focus: focusThreshold, exposure: exposureThreshold,
                                   faceQuality: faceQualityThreshold, takeGap: takeGapSec,
                                   rejectBurstDuplicates: sessionRejectBurstDuplicates)
        let targets = [thresholdsPath(in: dataDir)] + (photoDir != nil ? [thresholdsPath(in: sessionDir)] : [])
        pendingThresholdSave = (targets, state)  // 0.5 s 内退出时 flushPendingThresholdSave 写掉（审查 S05e）
        thresholdSaveTask = Task { [targets] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let data = try? JSONEncoder().encode(state) else { return }
            // 写不上只记日志：下次打开按「上次用的」打底，丢的只是这一次拖的滑杆（审查 S01）。
            for url in targets { SessionFiles.writeLogged(data, to: url) }
            self.pendingThresholdSave = nil
        }
    }

    /// One-knob presets so a first-time user never faces three raw sliders with
    /// opaque units. Any manual slider move flips the selection to 自定义 (nil).
    enum CullPreset: String, CaseIterable {
        case loose = "宽松"
        case standard = "标准"
        case strict = "严格"

        /// (focus, exposureClipPct, minFaceQuality). minFaceQuality is the
        /// CLOSE-UP threshold; the 景别 curve relaxes it for small faces, and
        /// burst groups use intra-group comparison instead.
        ///
        /// 对焦线按「等效模糊」定（VQ-02 / VQ-06；σ = 4000 万像素原图上的高斯模糊，合成集 photot 8 张，走 app 同一套解码和 ROI）：
        /// - 宽松 45：σ5（缩到屏幕上一看就糊）8/8 判，σ3 0/8 —— 明显跑焦才判；
        /// - 标准 60：σ3（放大到 100% 看得出软）7/8 判，σ2 0/8；
        /// - 严格 70：σ2 7/8 判，σ1.5（肉眼几乎看不出）0/8 —— 轻微糊也判。
        /// 清楚的（含 -1/-2EV、长边 2048 / 1024 / 768、裁到 40% 的特写、噪声）最低 81，严格档离它还有 14%。
        /// 都只在一台 X-T50、一位模特、合成模糊上量过：拿到真的跑焦片用「标注校准」的准确率报告重标。
        /// 以前是锐度 25 / 45 / 60：宽松档 σ8 都不判，严格档把暗一档、特写的清楚片判虚焦。
        var thresholds: (Double, Double, Double) {
            switch self {
            case .loose: return (45, 0.30, 0)
            case .standard: return (60, 0.15, 0.30)
            case .strict: return (70, 0.08, 0.45)
            }
        }

        /// 升级前这一档的锐度线（旧刻度）：按档迁移的锚点（BatchStore.legacyFocus）。
        var legacySharpness: Double {
            switch self {
            case .loose: return 25
            case .standard: return 45
            case .strict: return 60
            }
        }

        /// 预设的悬停说明：这一档大概抓多糊的（等效模糊），一句话（11-10 U7：不常驻长说明）。
        var focusHelp: String {
            switch self {
            case .loose: return "宽松：明显跑焦才判虚焦（缩到屏幕上一眼看得出糊）"
            case .standard: return "标准：放大到 100% 看得出发软就判虚焦"
            case .strict: return "严格：轻微发软也判虚焦，偶尔会冤枉清楚的"
            }
        }
    }

    /// 对焦的显示刻度：layer1 存 focus_ratio 本身（清楚的约 0.08–0.12），界面、滑杆、thresholds.json 用它乘 1000。
    nonisolated static let focusScale = 1000.0
    /// 「对焦下限」滑杆、直方图的范围。
    nonisolated static let focusRange = 0.0...150.0

    /// 读进来的对焦线夹到滑杆范围（手改 thresholds.json 写的 1e19、负数不能让界面 Int(...) 崩，审查 EC-04）。
    nonisolated static func clampFocus(_ v: Double) -> Double {
        clampThreshold(v, to: focusRange, fallback: CullPreset.standard.thresholds.0)
    }

    /// 另外三根滑杆的范围（BatchView 右栏的 Slider 写的就是这几个数，改一边要改另一边）：thresholds.json 读进来夹到这里（EC-04）。
    nonisolated static let exposureRange = 0.005...0.5
    nonisolated static let faceQualityRange = 0.0...1.0
    nonisolated static let takeGapRange = 1.0...60.0

    /// 夹到范围里；非有限的给 fallback。
    nonisolated static func clampThreshold(_ v: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        guard v.isFinite else { return fallback }
        return min(range.upperBound, max(range.lowerBound, v))
    }

    /// 旧刻度（锐度）→ 新刻度（对焦）的分段线性映射，锚点 0→0、三档的旧线 → 三档的新线、150→150，两头斜率 1 往外延。
    /// 严格单调：老结果的每张照片（没有 focus_ratio）用 legacyFocus(锐度) 和 legacyFocus(旧线) 比，等价于锐度和旧线比 ——
    /// 没重新分析的老场次，虚焦判决逐张和升级前一样（含「正好等于线不判」）。
    nonisolated static func legacyFocus(fromSharpness x: Double) -> Double {
        piecewise(x, sharpnessToFocus)
    }

    /// legacyFocus 的反函数：写 thresholds.json 时顺手把对焦线折回旧刻度存进 sharpness，退回旧版本时还能用。
    nonisolated static func legacySharpness(fromFocus y: Double) -> Double {
        piecewise(y, focusToSharpness)
    }

    /// 锚点只算一次：老场次每拖一下滑杆，每张照片都要折算一遍（判决、直方图、临界）。
    nonisolated private static let sharpnessToFocus: [(Double, Double)] =
        [(0, 0)] + CullPreset.allCases.map { ($0.legacySharpness, $0.thresholds.0) } + [(150, 150)]
    nonisolated private static let focusToSharpness: [(Double, Double)] = sharpnessToFocus.map { ($0.1, $0.0) }

    /// 过锚点的分段线性，两头斜率 1 往外延（锚点按 x 升序；正好落在锚点上直接给锚点的 y，三档的线来回折不走样）。
    nonisolated private static func piecewise(_ x: Double, _ anchors: [(Double, Double)]) -> Double {
        guard x.isFinite, let first = anchors.first, let last = anchors.last else { return x }
        if x <= first.0 { return first.1 + (x - first.0) }
        if x >= last.0 { return last.1 + (x - last.0) }
        for k in 1..<anchors.count {
            let (x0, y0) = anchors[k - 1], (x1, y1) = anchors[k]
            if x == x1 { return y1 }
            if x < x1 { return y0 + (x - x0) * (y1 - y0) / (x1 - x0) }
        }
        return last.1
    }

    /// 判虚焦、直方图、临界、阈值建议用的对焦值：新分析的是 focus_ratio × focusScale；老结果没有就按锐度折算（legacyFocus）。
    nonisolated static func focusValue(_ item: BatchItem) -> Double {
        item.focus ?? legacyFocus(fromSharpness: item.sharpness)
    }

    /// 界面上写的对焦：整数；老结果是按锐度折算的，前面带「≈」（重新分析以后才是量出来的）。
    nonisolated static func focusText(_ item: BatchItem) -> String {
        let text = String(format: "%.0f", focusValue(item))
        return item.focus == nil ? "≈" + text : text
    }

    /// Derived from the slider values (nil = 自定义) instead of stored: a stored
    /// flag started every launch at 自定义 even when the numbers matched 标准.
    var currentPreset: CullPreset? {
        CullPreset.allCases.first {
            $0.thresholds == (focusThreshold, exposureThreshold, faceQualityThreshold)
        }
    }

    func applyPreset(_ preset: CullPreset) {
        batchingThresholds = true
        let (focus, exposure, quality) = preset.thresholds
        focusThreshold = focus
        exposureThreshold = exposure
        faceQualityThreshold = quality
        batchingThresholds = false
        onThresholdEdited()
    }

    private func onThresholdEdited() {
        guard !batchingThresholds else { return }
        applyThresholdChange()
        scheduleThresholdSave()
    }

    /// 换了间隔就地重切「场」。不碰 burstGroup，所以判决一个字都不会变 ——
    /// 变的只有堆栈怎么分堆。
    private func onTakeGapEdited() {
        guard !batchingThresholds else { return }
        var updated = items
        Self.assignTakes(&updated, gapSec: takeGapSec)
        items = updated
        rebuildGroupSizes()
        // 判决不受影响（场不参与任何判决规则），但 pendingTakeCount 住在 Derived
        // 里，得跟着重算一次。
        applyThresholds()
        scheduleThresholdSave()
    }

    // MARK: - Derived snapshot (rebuilt once per verdict pass, read by every render)

    /// Everything the status bar, top bar, chips and sliders display. These
    /// were computed properties over `items`; a single body pass read
    /// verdictCounts nine times and each arrow-key repeat re-filtered 3000
    /// large structs a dozen times over. Now applyThresholds builds this once.
    struct Derived {
        var verdictCounts: (reject: Int, usable: Int, pick: Int) = (0, 0, 0)
        var reasonCounts: [String: Int] = [:]
        var chapterSegments: [ChapterSegment] = []
        var chapterWarnings: [String] = []
        var borderlineCount = 0
        /// 还需要人取舍的「场」数（定义见 isPendingTake）。一场里已经定成 1 张精选、
        /// 其余废片的，活儿干完了，不该再占着网格。顶栏每次重绘都读它,
        /// 所以和 verdictCounts 一起在 rebuildDerived 里算一次,别做成 O(n) 计算属性。
        var pendingTakeCount = 0
        /// 待处理的场号，升序（= 时间顺序）。连拍挑选的 ⏎ 找下一组、网格的 D 跳场用，每次按键不再扫全部照片。
        var pendingTakes: [Int] = []
        /// 场内排名（1 起，只排没被淘汰的）：缩略图上的 #1 #2 #3。用户常从一场里
        /// 挑 3 张 —— 这告诉他算法眼里的前三是哪几张，他只需要否决而不是从零找。
        /// 纯展示，不碰判决。
        var takeRank: [String: Int] = [:]
        var thresholdSuggestions: [ThresholdSuggestion] = []
        /// 每场的成员下标（场按 id 递增 = 时间序，场内按拍摄顺序）。分组网格以前每次
        /// 按键都对 3000 张做一遍 Dictionary(grouping:) + 每场排序 —— 现在这里算一次，
        /// 视图只做 O(n) 的筛选。下标指向 `items`，只在 rebuildDerived 之后有效。
        var takeRows: [(take: Int, indices: [Int])] = []
        var recommendationSummary: (takes: Int, rejects: Int) = (0, 0)
        /// 按判决模式三个分区的成员下标（items 顺序）。以前 sectionItems 每次按键把
        /// 3000 张过滤三遍；现在只对本分区做临界/理由筛选。
        var byVerdict: [Verdict: [Int]] = [:]
        /// 控制面板四张直方图的分箱。以前每次重绘 `store.items.map(\.sharpness)` 出
        /// 3000 元素数组再进 Canvas 分箱 —— 按一下方向键就是 4 次。
        var focusBins: [Int] = []
        var exposureBins: [Int] = []
        var faceQualityBins: [Int] = []
        /// Rejects with no manual override — the appeal court's docket.
        var autoRejectCount = 0
        /// 真正经你手改过的张数（overrides 去掉「接受推荐」钉的）：状态栏「人工改判 N」。
        var manualOverrideCount = 0
        /// 其中 AI 经实时桥改的（aiOverrides）：状态栏「人工改判 N（其中 AI M）」。
        var aiOverrideCount = 0
        /// 上次写 XMP 之后判决变了的张数（从没写过 = 0，不提醒）。Lightroom / C1 看的是 XMP，
        /// 在这里改完忘了重写，那边还是旧结果。
        var xmpStaleCount = 0
        /// 客户选中里还在这一场的张数（状态栏、顶栏「客户选中 N」）。
        var clientPickCount = 0
        /// 判成废片、可客户点名要了的张数：「废片移到废纸篓」不动它们。
        var clientPickRejectCount = 0
        /// Photos with no burst sibling carrying a face-quality score: the only
        /// ones the ABSOLUTE face-quality line applies to (grouped photos are
        /// judged relative to their group's best), so the slider histogram
        /// shows just these instead of implying the line kills burst frames.
        var faceQualityAbsoluteValues: [Double] = []
        var indexByID: [String: Int] = [:]
        /// 每一场自己的那份小计（张数、理由、待处理、场内前三、推荐）：整场的数是它们加起来。改判只动几场，
        /// 局部重算把那几场的旧小计减掉、新小计加上（applyOverrideChange）。
        var takeStats: [Int: TakeStat] = [:]
        /// 场号 → takeRows 里第几行。
        var takeSlot: [Int: Int] = [:]
        /// 近似重复组 → 成员下标（items 顺序）。
        var burstIndices: [Int: [Int]] = [:]
        /// 场号 → 时间轴上的章节。
        var takeChapter: [Int: Int] = [:]
        /// 章节 → 成员下标（items 顺序）。
        var chapterMembers: [Int: [Int]] = [:]
        /// 近似重复组的闭眼 / 人脸质量基线（applyThresholds 第一趟算的）：拖阈值滑杆的快路径重判翻过线的那几张时用。
        var baselines = GroupBaselines()
    }

    /// 每个近似重复组睁得最开的 EAR、最好的人脸质量，和各有几张有这个数。只看照片本身，和三条线、判决都无关。
    struct GroupBaselines: Equatable {
        var bestEar: [Int: Double] = [:]
        var earCount: [Int: Int] = [:]
        var bestQ: [Int: Double] = [:]
        var qCount: [Int: Int] = [:]
    }

    /// 一场的小计。
    struct TakeStat: Equatable {
        var reject = 0, usable = 0, pick = 0
        var reasons: [String: Int] = [:]
        var autoReject = 0
        var clientPick = 0
        var clientPickReject = 0
        var pending = false
        /// 场内前三（没淘汰的 ≥ 2 张才排）。
        var ranks: [String] = []
        /// 「接受全部推荐」会动到这一场吗、会多出几张废片。
        var recTake = 0
        var recRejects = 0
    }

    /// 一场的小计。`indices` 要按 items 顺序（升序）：同分时谁排前面跟着它走，整场重算和局部重算得是同一个顺序。
    private func takeStat(_ indices: [Int], in items: [BatchItem]) -> TakeStat {
        var s = TakeStat()
        // 每张都读：先取成局部的（同名遮住属性，下面一个字不用改；优化分析 2026-11-18 PI-04）。
        let overrides = self.overrides, clientPicks = self.clientPicks
        var alive: [Int] = []
        for idx in indices {
            // 按下标就地读（let item = items[idx] 会整张拷一份；拖阈值滑杆的快路径一下要算几百场，PI-04）
            let verdict = items[idx].verdict
            switch verdict {
            case .reject: s.reject += 1
            case .usable: s.usable += 1
            case .pick: s.pick += 1
            }
            for reason in items[idx].rejectReasons { s.reasons[reason, default: 0] += 1 }
            if verdict == .reject, overrides[items[idx].id] == nil { s.autoReject += 1 }
            if !clientPicks.isEmpty, clientPicks.contains(items[idx].id) {  // 多半没有客户选中：不必每张算一遍 id 的哈希
                s.clientPick += 1
                if verdict == .reject { s.clientPickReject += 1 }
            }
            if verdict != .reject { alive.append(idx) }
        }
        s.pending = alive.count >= 2 && alive.contains { overrides[items[$0].id] == nil }
        if alive.count > 1 {
            // 和提名同一道锐度门（bestIndex）：近似重复组里糊一截的那张不标 #1。
            let soft = Self.softerInBurst(alive, in: items)
            let ranked = alive.sorted {
                Self.rankKey(items, $0, soft: soft.contains($0)) > Self.rankKey(items, $1, soft: soft.contains($1))
            }
            s.ranks = ranked.prefix(3).map { items[$0].id }
        }
        if alive.contains(where: { items[$0].verdict == .pick }) {
            let losers = alive.filter { items[$0].verdict == .usable && overrides[items[$0].id] == nil }.count
            if losers > 0 { s.recTake = 1; s.recRejects = losers }
        }
        return s
    }

    /// 把一场的小计加进（sign = 1）或减出（-1）整场的数。
    private static func fold(_ s: TakeStat, into d: inout Derived, sign: Int) {
        d.verdictCounts.reject += sign * s.reject
        d.verdictCounts.usable += sign * s.usable
        d.verdictCounts.pick += sign * s.pick
        for (reason, n) in s.reasons {
            let left = (d.reasonCounts[reason] ?? 0) + sign * n
            d.reasonCounts[reason] = left == 0 ? nil : left
        }
        d.autoRejectCount += sign * s.autoReject
        d.clientPickCount += sign * s.clientPick
        d.clientPickRejectCount += sign * s.clientPickReject
        d.recommendationSummary.takes += sign * s.recTake
        d.recommendationSummary.rejects += sign * s.recRejects
        if sign > 0 {
            for (i, id) in s.ranks.enumerated() { d.takeRank[id] = i + 1 }
        } else {
            for id in s.ranks { d.takeRank[id] = nil }
        }
    }

    /// 跟着判决变的那几样里还是整场扫一遍的（都轻）：待处理的场、人工改判数、三个分区、章节条、阈值建议、XMP 待更新。
    /// `chapters`：只有这几章的照片判决变了（局部重算），章节条只重算这几段；nil = 全部。
    private func finishDerived(_ d: inout Derived, chapters: Set<Int>? = nil) {
        d.pendingTakes = d.takeRows.compactMap { d.takeStats[$0.take]?.pending == true ? $0.take : nil }
        d.pendingTakeCount = d.pendingTakes.count
        let acceptedIDs = self.acceptedIDs  // 每个 key 都读（同名遮住属性，下面一个字不用改；优化分析 2026-11-18 PI-04）
        // 只数这一场现有的照片（审查 EC-02）：照片在访达里删了、改了名（认不回来的），改判还挂在旧 id 上，以前照样算进
        // 「人工改判 N」，网格里却数不出这么多 ✋。键原样留着（照片放回来、认回来还对得上），只是不算。
        d.manualOverrideCount = overrides.keys.filter { d.indexByID[$0] != nil && !acceptedIDs.contains($0) }.count
        d.aiOverrideCount = aiOverrides.keys.filter { d.indexByID[$0] != nil && isManual($0) }.count
        // 下面几趟都是整场扫：拿一份本地的（每次读 @Published 的 items 都要过一遍包装），按下标就地读字段，不整张拷出来。
        let items = self.items
        var rejects: [Int] = [], usables: [Int] = [], picks: [Int] = []
        for idx in items.indices {
            switch items[idx].verdict {
            case .reject: rejects.append(idx)
            case .usable: usables.append(idx)
            case .pick: picks.append(idx)
            }
        }
        var byVerdict: [Verdict: [Int]] = [:]
        if !rejects.isEmpty { byVerdict[.reject] = rejects }
        if !usables.isEmpty { byVerdict[.usable] = usables }
        if !picks.isEmpty { byVerdict[.pick] = picks }
        d.byVerdict = byVerdict
        var pendingByChapter: [Int: Int] = [:]
        for take in d.pendingTakes {
            if let chapter = d.takeChapter[take] { pendingByChapter[chapter, default: 0] += 1 }
        }
        if d.chapterMembers.count > 1 {
            // 代表照片的锐度门只用得着有近似重复的照片（落单的永远不算糊、也不当别人的参照）：先按 burstIndices 标出来，
            // 章节里只拿这些过 softerInBurst（每张都过要多一成滑杆的指令数，结果一样）。
            var inBurst = [Bool](repeating: false, count: items.count)
            for members in d.burstIndices.values where members.count > 1 {
                for idx in members where idx < inBurst.count { inBurst[idx] = true }
            }
            if let chapters, !d.chapterSegments.isEmpty {
                for k in d.chapterSegments.indices where chapters.contains(d.chapterSegments[k].chapter) {
                    let chapter = d.chapterSegments[k].chapter
                    d.chapterSegments[k] = Self.chapterSegment(chapter, members: d.chapterMembers[chapter] ?? [], in: items,
                                                               inBurst: inBurst, minKeepers: minKeepersPerChapter,
                                                               pending: pendingByChapter[chapter] ?? 0)
                }
            } else {
                // 有时间的章节按编号（= 时间顺序），无时间那段（-1）放最后。
                let order = d.chapterMembers.keys.sorted { a, b in
                    if (a == ChapterSegment.undatedID) != (b == ChapterSegment.undatedID) { return b == ChapterSegment.undatedID }
                    return a < b
                }
                d.chapterSegments = order.map {
                    Self.chapterSegment($0, members: d.chapterMembers[$0]!, in: items, inBurst: inBurst,
                                        minKeepers: minKeepersPerChapter, pending: pendingByChapter[$0] ?? 0)
                }
            }
            d.chapterWarnings = Self.chapterWarnings(d.chapterSegments, minKeepers: minKeepersPerChapter)
        } else {
            d.chapterSegments = []
            d.chapterWarnings = []
        }
        d.thresholdSuggestions = computeThresholdSuggestions()
        d.xmpStaleCount = xmpStale(in: items)
    }

    @Published private(set) var derived = Derived()

    var verdictCounts: (reject: Int, usable: Int, pick: Int) { derived.verdictCounts }
    var reasonCounts: [String: Int] { derived.reasonCounts }
    var chapterSegments: [ChapterSegment] { derived.chapterSegments }
    var chapterWarnings: [String] { derived.chapterWarnings }
    var borderlineCount: Int { derived.borderlineCount }
    var pendingTakeCount: Int { derived.pendingTakeCount }
    var manualOverrideCount: Int { derived.manualOverrideCount }
    var aiOverrideCount: Int { derived.aiOverrideCount }
    /// 状态栏那一句：「人工改判 N」，其中有 AI 经实时桥改的再带「（其中 AI M）」。
    var manualOverrideLabel: String {
        let ai = aiOverrideCount
        let tail = ai > 0 ? "（其中 AI \(ai)）" : ""
        return "人工改判 \(manualOverrideCount)" + tail
    }
    var pendingTakes: [Int] { derived.pendingTakes }

    /// 「待处理」的场：还留着 2 张以上没淘汰，而且其中还有没经你手的（自动判的）。
    /// 以前只看"存活 ≥2"：K 勾两张定案（两张手判精选、其余手判废片）的场永远算待处理，
    /// D 和连拍挑选的 ⏎ 会一直绕回这些早就定完的场。全经你手定过的就是定完了。
    func isPendingTake(alive: [BatchItem]) -> Bool {
        Self.isPendingTake(alive: alive, overrides: overrides)
    }

    /// 同上，overrides 由调用的人给（网格每场循环外取一次，不在循环里一场一场读 @Published，优化分析 2026-11-18 PI-03）。
    static func isPendingTake(alive: [BatchItem], overrides: [String: Verdict]) -> Bool {
        alive.count >= 2 && alive.contains { overrides[$0.id] == nil }
    }
    var takeRank: [String: Int] { derived.takeRank }
    var thresholdSuggestions: [ThresholdSuggestion] { derived.thresholdSuggestions }
    var takeRows: [(take: Int, indices: [Int])] { derived.takeRows }
    var byVerdict: [Verdict: [Int]] { derived.byVerdict }
    var focusBins: [Int] { derived.focusBins }
    var exposureBins: [Int] { derived.exposureBins }
    var faceQualityBins: [Int] { derived.faceQualityBins }

    // 直方图的坐标轴。视图和分箱必须用同一组，否则线画错位置。
    static let histogramBinCount = 40
    static let focusHistRange = focusRange
    static let exposureHistRange = 0.005...0.5
    static let faceQualityHistRange = 0.0...1.0
    static let captureGapHistRange = 0.0...60.0

    static func histogramBins(_ values: [Double], range: ClosedRange<Double>, sqrtScale: Bool) -> [Int] {
        var bins = [Int](repeating: 0, count: histogramBinCount)
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return bins }
        for v in values {
            var f = max(0, min(1, (v - range.lowerBound) / span))
            if sqrtScale { f = f.squareRoot() }
            bins[min(histogramBinCount - 1, Int(f * Double(histogramBinCount)))] += 1
        }
        return bins
    }
    var autoRejectCount: Int { derived.autoRejectCount }
    var xmpStaleCount: Int { derived.xmpStaleCount }
    /// 这一场写过 XMP 没有（xmp_state.json 在）：没写过时 xmpStaleCount 永远是 0，MCP 的概览要分得清「没过期」和「没写过」。
    var xmpEverWritten: Bool { xmpState != nil }
    /// 上次写进 XMP 的时间（XMPState.writtenAt）：没写过、旧版本写的那份没记 = nil。
    var xmpLastWritten: Date? { xmpState?.writtenAt }
    var clientPickCount: Int { derived.clientPickCount }
    var clientPickRejectCount: Int { derived.clientPickRejectCount }
    /// 「废片移到废纸篓」默认真会移的张数：废片里去掉客户选中的（客户点名要精修的照片不扔）、拼图里在用的
    /// （不挖空拼图页、印样帧、存好的方案，见 collageInUseIDs）。
    var trashableRejectCount: Int { verdictCounts.reject - clientPickRejectCount - collageProtectedRejectCount }
    /// 「废片移到废纸篓」默认要移的那些照片（和上面的张数是同一个条件）。拼图工程这次没读进来（collageInUseUnknown）：
    /// 说不清哪些在拼图里用，默认一张都不移。
    var trashableRejects: [BatchItem] {
        guard collageInUseUnknown == nil else { return [] }
        return items.filter { $0.verdict == .reject && !clientPicks.contains($0.id) && !collageInUseIDs.contains($0.id) }
    }
    /// 确认框里点「连这些一起移」时要移的：拼图里在用的也算上，客户选中的照样不动。
    var trashableRejectsIncludingCollage: [BatchItem] {
        items.filter { $0.verdict == .reject && !clientPicks.contains($0.id) }
    }

    // MARK: - 拼图在用的照片（「废片移到废纸篓」默认不动）

    /// 拼图各页（格子、图层、印样帧）和方案栏各方案用到的照片 id。AppModel 从内存里的 CollageStore 推过来（不读防抖
    /// 保存的 collage.json）；没接（--verdicts、--client-import 这类只开批量页的无头入口）= 空。只在托盘里的不算。
    @Published private(set) var collageInUseIDs: Set<String> = []
    /// 拼图工程这次没读进来（读不出来、解不开：原件还在盘上或挪成了 .corrupt，内存里是空工程）的原因：说不清哪些照片在拼图里
    /// 用，「废片移到废纸篓」默认一张都不移，确认框里只给「连这些一起移」（审查跟进：以前拿到的是空工程，一张都不拦）。
    /// nil = 读进来了，或者没接拼图（只开批量页的无头入口）。
    @Published private(set) var collageInUseUnknown: String?
    /// 现取一次（先让拼图工程挂到这一场再读）：AppModel 设。点「废片移到废纸篓」和真移之前走 refreshCollageInUse()。
    var collageInUseSource: (() -> (ids: Set<String>, unknown: String?))?

    func setCollageInUse(_ ids: Set<String>, unknown: String?) {
        if ids != collageInUseIDs { collageInUseIDs = ids }
        if unknown != collageInUseUnknown { collageInUseUnknown = unknown }
    }

    func refreshCollageInUse() {
        if let source = collageInUseSource {
            let state = source()
            setCollageInUse(state.ids, unknown: state.unknown)
        }
    }

    /// 废片里客户没选中、但拼图里在用的张数：默认不移，确认框里可以选「连这些一起移」。只查拼图那一份 id，不扫整场。
    /// 拼图工程没读进来时是客户没选中的全部废片（哪张在用说不清）。
    var collageProtectedRejectCount: Int {
        if collageInUseUnknown != nil { return verdictCounts.reject - clientPickRejectCount }
        return collageInUseIDs.reduce(0) { n, id in
            guard let item = item(withID: id), item.verdict == .reject, !clientPicks.contains(id) else { return n }
            return n + 1
        }
    }

    /// 写进 XMP 的那几样：判决（色标 / -1 废片）、星级（判决定档，VLM 表情分只在档内排先后），
    /// 客户选中（紫色标）。`c` 只在客户选中时是 true，其余一律 nil（不是 false）：老的 xmp_state.json
    /// 没有这个键，没选中的照片比对起来和以前一模一样，升级后不会整场变「XMP 过期」。
    struct XMPMark: Codable, Equatable {
        let v: String
        let s: Int
        var c: Bool? = nil
    }

    /// 这一场写过的 XMP（xmp_state.json）：每张最后一次**真正写进去**的样子，加上别的软件写的、
    /// 我们没碰的那些。nil = 这一场还没写过，不提醒。
    private struct XMPState: Codable {
        var marks: [String: XMPMark] = [:]
        var foreign: Set<String> = []
        /// foreign 已按现在的归属规则复查过。旧版本存的没有这个字段（见 recheckForeignSidecars）。
        var foreignRechecked: Bool?
        /// 上次写 XMP 时认出来的同名冲突（几张照片共用一个 .xmp，整组没写）。旧版本没有这个字段 = nil。
        var sharedSidecar: Set<String>?
        /// 上次写 XMP 真写进去（或盘上本来就对）至少一张的时间：exportXMP 写完时记，只碰到别人的 sidecar、一张都没写进去
        /// 的那次不改它；复查别人的 sidecar（recheckForeignSidecars）、挪场次重写这份文件都原样带过去 —— 所以不拿文件的
        /// mtime 当它。旧版本写的没有这个字段 = nil（MCP 概览就不报 last_written）。
        var writtenAt: Date?
    }
    private var xmpState: XMPState?
    private var xmpStatePath: URL { sessionDir.appendingPathComponent("xmp_state.json") }
    /// xmp_state.json 在、却读不进来（解不开 / 读不出来）的原因（优化分析 NR4）：说不清上次写进 XMP 的是什么。以前 try? 读、
    /// 失败就当这一场没写过 —— 「待更新」恒为 0，「只写改了的」退化成整场写，把我们的星级写进 LR 改过的 sidecar（S17 那种）。
    /// 现在照 overrides 那几份的口径：解不开的挪成 .corrupt-<时间>.json、提示；读不出来、挪不开的提示，这一场不改写它
    /// （xmpStateWriteRefused）。两种都按「不知道」处理：「XMP 待更新」不提醒、「只写改了的」不写（说清楚为什么）；
    /// 菜单「全部重写 XMP」是用户明说要整场重写，照常能用。写成功一次（挪开那种）就又知道了。nil = 读进来了或者没写过。
    private(set) var xmpStateUnknown: String?
    /// xmp_state.json 原件读不出来、挪不开：这一场不改写它（拿内存里的去盖，原件就没了）。
    private var xmpStateWriteRefused = false

    private func loadXMPState() {
        xmpState = nil
        xmpStateUnknown = nil
        xmpStateWriteRefused = false
        let name = "XMP 记录 xmp_state.json"
        let unknownTail = "：说不清哪些照片在 LR / C1 里改过，「XMP 待更新」先不提醒、「只更新改了的」先不能用"
        switch SessionFiles.read(XMPState.self, at: xmpStatePath) {
        case .missing:
            break
        case .ok(let state):
            xmpState = state
        case .corrupt(let moved?):
            let why = "\(name) 解不开（被手改过或写坏了），原件已挪成 \(moved.lastPathComponent)"
            xmpStateUnknown = why
            addDataNotice(sessionLabel + "的 " + why + unknownTail + "；菜单「全部重写 XMP」会整场重写，LR 里改过的星级会被盖回去" +
                          "（文件在 \(sessionDir.path)）")
        case .corrupt(nil):
            let why = "\(name) 解不开、也挪不开"
            xmpStateUnknown = why
            xmpStateWriteRefused = true
            addDataNotice(sessionLabel + "的 " + why + unknownTail + "，为免覆盖这一场也不改写它（修好或移走这个文件后重新打开这一场；" +
                          "文件在 \(sessionDir.path)）")
        case .unreadable(let reason):
            let why = "\(name) 读不出来（\(reason)）"
            xmpStateUnknown = why
            xmpStateWriteRefused = true
            addDataNotice(sessionLabel + "的 " + why + unknownTail + "，为免覆盖这一场也不改写它（重新打开这一场再读一次；" +
                          "文件在 \(sessionDir.path)）")
        }
    }

    /// 写 xmp_state.json：原件读不出来、挪不开的这一场不写；写失败只记日志（丢了的是「待更新」的提醒，菜单「全部重写 XMP」
    /// 补得回来，不值得一条红条 —— 和阈值、确认表记录一样，以前 try? 吞掉，日志里都没有）。写成功了就又「知道」了。
    private func writeXMPState(_ state: XMPState) {
        guard !xmpStateWriteRefused else {
            SessionFiles.log.notice("xmp_state.json 原件读不出来，这一场不改写它")
            return
        }
        guard let data = try? JSONEncoder().encode(state) else { return }
        if SessionFiles.writeLogged(data, to: xmpStatePath) { xmpStateUnknown = nil }
    }

    /// 旧版本把本工具更早写的 sidecar（rate.py 的 culling-poc 标记）也记成了「别人的」，「XMP 过期」
    /// 从来不算它们 —— 升级后不重新导一次，改判了也不提醒，LR/C1 一直是旧星级。打开场次时按现在的规则
    /// 复查一次：是我们自己的就从 foreign 拿出来（没有 marks = 没写过，算过期，下次写 XMP 整份重写）。
    /// 只查一次（记 foreignRechecked），大场次别每次打开都读几千个 sidecar；照片文件夹不在（硬盘没插）先不查。
    private func recheckForeignSidecars() {
        guard var state = xmpState, state.foreignRechecked != true,
              let dir = photoDir, FileManager.default.fileExists(atPath: dir.path) else { return }
        let paths = Dictionary(items.map { ($0.id, $0.rawPath) }, uniquingKeysWith: { first, _ in first })
        for id in state.foreign {
            guard let raw = paths[id] else { continue }
            let url = URL(fileURLWithPath: raw).deletingPathExtension().appendingPathExtension("xmp")
            if let data = try? Data(contentsOf: url), XMPSidecar.isOwn(data) { state.foreign.remove(id) }
        }
        saveXMPState(state)
    }

    /// 移进废纸篓的照片从 XMP 记录里拿掉（优化分析 NP6）：以前留着，写过 XMP 又移过废片的场次（正常流程）以后每次打开都有
    /// 「对不上照片的键」，remapOrphanKeys 每次都去认一遍。照片连同旁边的 .xmp 进了废纸篓；放回原处、重新分析以后按没写过算
    /// （「XMP 待更新」里有它，点一下照常写）。只动 marks / foreign / sharedSidecar，复查标记、上次写的时间原样留着；
    /// 记录读不进来（xmpState 是 nil）、原件不让改写（xmpStateWriteRefused）的照旧不碰。不是 private：--persist-selftest
    /// 直接调它（真移废片会往系统废纸篓里放东西，自检不走那一步）。
    func dropXMPMarks(_ ids: Set<String>) {
        guard var state = xmpState else { return }
        var changed = false
        for id in ids {
            if state.marks.removeValue(forKey: id) != nil { changed = true }
            if state.foreign.remove(id) != nil { changed = true }
            if state.sharedSidecar?.remove(id) != nil { changed = true }
        }
        guard changed else { return }
        xmpState = state
        writeXMPState(state)
    }

    private func saveXMPState(_ state: XMPState) {
        var state = state
        // 这里写下的 foreign 都是按现在的规则判的（导出时逐张判过，或者刚复查过）。
        state.foreignRechecked = true
        xmpState = state
        writeXMPState(state)
    }

    /// 和 XMP 对不上的张数：写过的按「判决 + 星级」比；从没写进去的（新照片、上次写失败的）也算；
    /// 别的软件的 XMP 我们不碰，不算。
    /// 上次写 XMP 的记录读不进来（xmpStateUnknown，NR4）：不知道，不提醒（点下去「只更新改了的」也不写）。
    private func xmpStale(in items: [BatchItem]) -> Int {
        guard xmpStateUnknown == nil, let state = xmpState else { return 0 }
        let clientPicks = self.clientPicks  // 每张都读（同名遮住属性，下面一个字不用改；优化分析 2026-11-18 PI-04）
        var n = 0
        for item in items where Self.xmpNeedsWrite(item, state: state, clientPick: clientPicks.contains(item.id)) {
            n += 1
        }
        return n
    }

    /// 这一张要不要（重）写 XMP：别的软件的、合并不了的不算（菜单「全部重写 XMP」才再试）；记下的样子和现在的
    /// 不一样（含从没写进去的）就要。状态栏「XMP 待更新 N 张」的 N 和点它时「只写改了的」挑哪几张都用这一个判断，
    /// 两边不会算岔。不查 sidecar 在不在：xmpStale 在派生数据重算里跑（拖滑杆也算），丢了的、被别的软件整份
    /// 覆盖的交给菜单里的全部重写。
    private static func xmpNeedsWrite(_ item: BatchItem, state: XMPState, clientPick: Bool) -> Bool {
        !state.foreign.contains(item.id) && state.marks[item.id] != xmpMark(item, clientPick: clientPick)
    }

    /// 这一场写过 XMP 没有（菜单上叫「写入 XMP」还是「全部重写 XMP」）。xmp_state.json 在、却读不进来的也算写过（NR4）：
    /// 点下去是整场重写，菜单得照实叫「全部重写」。
    var hasWrittenXMP: Bool { xmpState != nil || xmpStateUnknown != nil }

    /// 「XMP 待更新」里因为同名共用一个 .xmp 写不了的张数（上次写 XMP 时认出来的、还在这一场、还算待更新的）。
    var xmpSharedSidecarCount: Int {
        guard let state = xmpState, let shared = state.sharedSidecar else { return 0 }
        return shared.reduce(0) { n, id in
            guard let item = item(withID: id) else { return n }
            return n + (Self.xmpNeedsWrite(item, state: state, clientPick: clientPicks.contains(id)) ? 1 : 0)
        }
    }

    /// XMP 里的星级和色标。导出和「XMP 过期」比对共用这一份，两边不会算岔。
    /// 判决定星级档：精选 4–5、可用 2–3、废片 -1 —— 精选永远比可用星多，LR 里按「≥4 星」筛精修
    /// 不会漏掉你亲手定的精选。VLM 表情分只在档内排先后（表情好的精选 5 星、表情差的可用 2 星）；
    /// 以前星级直接等于表情分，表情分 1 的精选只有 1 星，排在 4 星的可用后面。
    /// 没跑过 VLM 的：精选 4、可用 3，和以前一样（老场次不会因此全变「XMP 过期」）。
    /// 客户选中的色标是紫色（压过判决的绿 / 红），星级照判决不变。
    static func xmpRating(_ item: BatchItem, clientPick: Bool = false) -> (stars: Int, label: String?) {
        let stars: Int
        switch item.verdict {
        case .reject: stars = -1    // Bridge/LR read -1 as "rejected"; C1 filters by the red label instead
        case .pick: stars = (item.expressionScore ?? 0) >= 4 ? 5 : 4
        case .usable: stars = (item.expressionScore ?? 3) >= 3 ? 3 : 2
        }
        return (stars, clientPick ? clientPickLabel : xmpLabel(item.verdict))
    }

    /// 客户选中的色标：LR / C1 里按紫色一筛就是要精修的那些。
    static let clientPickLabel = "Purple"

    /// 上次写进这张 XMP 的色标（xmp_state.json 里记的那份）：客户选中 = 紫，否则按判决。
    /// 别人的 sidecar 里色标还是它才算「我们写的」，这次不要了才拿掉（XMPSidecar.merged 的 lastLabel）。
    static func writtenLabel(_ mark: XMPMark) -> String? {
        if mark.c == true { return clientPickLabel }
        return Verdict(rawValue: mark.v).flatMap(xmpLabel)
    }

    /// 判决对应的色标：精选绿、废片红（LR 和 C1 都能按色标筛），可用不带。
    static func xmpLabel(_ verdict: Verdict) -> String? {
        switch verdict {
        case .reject: return "Red"
        case .pick: return "Green"
        case .usable: return nil
        }
    }

    static func xmpMark(_ item: BatchItem, clientPick: Bool = false) -> XMPMark {
        XMPMark(v: item.verdict.rawValue, s: xmpRating(item).stars, c: clientPick ? true : nil)
    }

    func item(withID id: String) -> BatchItem? {
        // The index is rebuilt by applyThresholds; guard against an `items`
        // assignment that ever skips it so a stale index can't go out of bounds.
        guard let idx = derived.indexByID[id], idx < items.count, items[idx].id == id else {
            return items.first { $0.id == id }
        }
        return items[idx]
    }

    /// burst_group -> member count. 只给"近似重复"用（相对基线是否成立、自动
    /// 只留最佳），堆栈的 ×N 角标看的是 takeSizes。
    /// Cached: group membership only changes when a new analysis loads, but the
    /// grid re-renders on every slider tick / focus change and reads this 3×.
    private(set) var groupSizes: [Int: Int] = [:]
    /// take -> member count，堆栈 ×N 角标和「多张场」统计。
    private(set) var takeSizes: [Int: Int] = [:]

    /// 每台机身上相邻两张的拍摄间隔（秒），用来画「同一场最大间隔」滑杆下面那张
    /// 直方图 —— 摄影师按快门的节奏分布，一眼能看出该把线画在哪。
    private(set) var captureGaps: [Double] = []
    /// 拍摄间隔直方图的分箱，随 captureGaps 一起算。
    private(set) var captureGapBins: [Int] = []

    private func rebuildGroupSizes() {
        var sizes: [Int: Int] = [:]
        var takes: [Int: Int] = [:]
        for item in items {
            sizes[item.burstGroup, default: 0] += 1
            takes[item.take, default: 0] += 1
        }
        groupSizes = sizes
        takeSizes = takes

        var gaps: [Double] = []
        let byCamera = Dictionary(grouping: items.filter { $0.captureTime != nil }, by: \.body)
        for (_, shots) in byCamera {
            let times = shots.compactMap(\.captureTime).sorted()
            for i in 1..<max(1, times.count) {
                gaps.append(times[i].timeIntervalSince(times[i - 1]))
            }
        }
        captureGaps = gaps
        captureGapBins = Self.histogramBins(gaps, range: Self.captureGapHistRange, sqrtScale: true)
        bodies = Self.bodySummary(items, offsets: bodyOffsets)
    }

    private func rebuildDerived(baselines: GroupBaselines) {
        var d = Derived()
        d.baselines = baselines
        let groupQCount = baselines.qCount
        // 整场循环、排序的比较（每比一次读两下）里读的 items 先取一份本地的（同名遮住属性，下面一个字不用改；
        // 优化分析 2026-11-18 PI-04）：以前排序 n log n 次比较、每次两遍 @Published 的包装再整张拷出 BatchItem。
        let items = self.items
        let focus = focusThreshold, clip = exposureThreshold, quality = faceQualityThreshold
        d.indexByID.reserveCapacity(items.count)
        for (idx, item) in items.enumerated() {
            d.indexByID[item.id] = idx
            if Self.isBorderline(item, focus: focus, exposure: clip, faceQuality: quality) { d.borderlineCount += 1 }
            if let q = item.faceQuality, (groupQCount[item.burstGroup] ?? 0) < 2 {
                d.faceQualityAbsoluteValues.append(q)
            }
            d.burstIndices[item.burstGroup, default: []].append(idx)
            // 时间轴上每章标「还有几场连拍没定」：场不会跨章（场内相邻两张 ≤ 几十秒，章节之间
            // 隔着 15 分钟以上），所以拿任意一张成员的章节就是整场的章节。
            let chapter = Self.timelineChapter(of: item)
            d.takeChapter[item.take] = chapter
            d.chapterMembers[chapter, default: []].append(idx)
        }
        d.focusBins = Self.histogramBins(items.map(Self.focusValue), range: Self.focusHistRange, sqrtScale: false)
        d.exposureBins = Self.histogramBins(items.map(\.worstClipPct), range: Self.exposureHistRange, sqrtScale: true)
        d.faceQualityBins = Self.histogramBins(d.faceQualityAbsoluteValues, range: Self.faceQualityHistRange, sqrtScale: false)
        let order = items.indices.sorted { a, b in
            // 按下标就地读字段，不整张拷出来。
            if items[a].take != items[b].take { return items[a].take < items[b].take }
            let ta = items[a].captureTime ?? .distantPast, tb = items[b].captureTime ?? .distantPast
            return ta != tb ? ta < tb : items[a].id < items[b].id
        }
        var rows: [(take: Int, indices: [Int])] = []
        for idx in order {
            if rows.last?.take == items[idx].take { rows[rows.count - 1].indices.append(idx) }
            else { rows.append((items[idx].take, [idx])) }
        }
        d.takeRows = rows
        for (slot, row) in rows.enumerated() {
            d.takeSlot[row.take] = slot
            let stat = takeStat(row.indices.sorted(), in: items)
            d.takeStats[row.take] = stat
            Self.fold(stat, into: &d, sign: 1)
        }
        finishDerived(&d)
        derived = d
        derivedStamp = currentStamp
    }

    /// derived 是照哪一份 items、哪一组线算的。对不上 = 中间有东西变了还没整场重算，改判就不走局部重算。
    private struct DerivedStamp: Equatable {
        var itemsRevision = -1
        var focus = 0.0, exposure = 0.0, faceQuality = 0.0
        var dedupe = false
        var minKeepers = 0
        var clientPicks = 0
    }
    private var derivedStamp = DerivedStamp()
    private var currentStamp: DerivedStamp {
        DerivedStamp(itemsRevision: itemsRevision, focus: focusThreshold, exposure: exposureThreshold,
                     faceQuality: faceQualityThreshold, dedupe: rejectBurstDuplicates,
                     minKeepers: minKeepersPerChapter, clientPicks: clientPicks.count)
    }

    // MARK: - Sort order (拍摄时间 / 文件名)

    enum SortOrder: String, CaseIterable {
        case captureTime = "拍摄时间"
        case filename = "文件名"
        /// 评分高的在前（表情 > 近似重复里糊一截的靠后 > 人脸质量 > 锐度，同 rankKey）—— 交付前过最终
        /// 选片时精选区最好的排最前。只在载入、换排序时排一次（不跟着滑杆、改判重排），所以锐度门不看判决，
        /// 在全部照片里比（见 sort）；按判决分区显示，精选在精选区，和场内名次不打架。
        case score = "评分"
    }

    /// Two-camera weddings interleave DSCF/_DSC by filename; capture time is
    /// what the photographer means by "in order". Persisted app-wide.
    @Published var sortOrder: SortOrder = SortOrder(
        rawValue: UserDefaults.standard.string(forKey: "batch.sortOrder") ?? "") ?? .captureTime {
        didSet {
            if !AppRuntime.headless { UserDefaults.standard.set(sortOrder.rawValue, forKey: "batch.sortOrder") }
            var sorted = items
            Self.sort(&sorted, by: sortOrder)
            items = sorted
            applyThresholds()
        }
    }

    /// Stable: ties (and undated photos, which sort last) fall back to the
    /// manifest order so two runs never disagree.
    static func sort(_ array: inout [BatchItem], by order: SortOrder) {
        switch order {
        case .filename:
            array.sort { $0.order < $1.order }
        case .score:
            // 和提名、#1 #2 #3 同一把尺子（rankKey，优化分析 2026-11-18 VQ-03 收尾）。这里排的时候判决多半还是旧的
            // （载入时还没判），排完也不跟着判决重排（重排会挪 items 的下标，改判的局部重算对不上整场重算），所以不看判决：
            // 锐度门在全部照片里比，两次打开排出来一样。没有表情分时糊一截的会沉到同一区的后面，这正是要的。
            // 键先算好：比较里每次算锐度门、拷两张 BatchItem 是 n log n 次。
            let soft = softerInBurst(Array(array.indices), in: array)
            let keys = array.indices.map { rankKey(array[$0], soft: soft.contains($0)) }
            let order = array.indices.sorted { a, b in
                keys[a] == keys[b] ? array[a].order < array[b].order : keys[a] > keys[b]
            }
            array = order.map { array[$0] }
        case .captureTime:
            array.sort { a, b in
                switch (a.captureTime, b.captureTime) {
                case let (ta?, tb?) where ta != tb: return ta < tb
                case (nil, .some): return false
                case (.some, nil): return true
                default: return a.order < b.order
                }
            }
        }
    }

    /// App Support root (settings.json, runtime/, sessions/ live here).
    let dataDir: URL
    /// The culling-poc Python checkout, needed only for the optional VLM step.
    /// Mutable: the migration import repoints it at the imported runtime copy.
    @Published var pythonRoot: URL
    private var cancelFlag = AnalysisEngine.CancelFlag()
    /// VLM / 复审的 uv 子进程。不是 private：--quit-selftest 拿它起假的 uv，核对退出时整组停掉。
    let processBox = ProcessBox()
    /// 分析、VLM、复审期间防闲置睡眠（审查 S05c，见 QuitSafety.swift）；退出确认框看它知道在跑哪一种。
    let longTasks = LongTaskRegistry()

    // MARK: - Sessions (one shoot = one folder = one persistent dataset)

    struct SessionEntry: Codable, Identifiable, Hashable {
        let key: String
        let path: String
        let name: String
        var lastAnalyzed: String
        var photoCount: Int
        /// Security-scoped bookmark of the photo folder — re-grants file access
        /// after relaunch for TCC-protected locations (桌面/文稿/外置盘), where a
        /// bare path would open the session but fail on XMP/导出 writes.
        /// Optional so pre-bookmark sessions.json files still decode.
        var bookmark: Data? = nil
        var id: String { key }
    }

    @Published private(set) var recentSessions: [SessionEntry] = []
    /// Artifacts for the CURRENT shoot (manifest/layer JSONs, previews, overrides).
    private(set) var sessionDir: URL

    private var sessionsIndexPath: URL { dataDir.appendingPathComponent("sessions.json") }

    /// Stable FNV-1a hash of the folder path — survives restarts (Swift's
    /// hashValue doesn't), filesystem-safe, collision-irrelevant at this scale.
    nonisolated static func sessionKey(for folder: URL) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in folder.standardizedFileURL.path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    init(dataDir: URL, pythonRoot: URL) {
        self.dataDir = dataDir
        self.pythonRoot = pythonRoot
        self.sessionDir = dataDir.appendingPathComponent("sessions/default")
        // 退出时把没存上的判决、客户选中、对时再写一次（审查 S01）。拦住退出要 NSApplicationDelegateAdaptor，不在这里做。
        persistTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.retryPersist() }
        }
        // 退出时 VLM / 复审的 uv、python 子进程跟着停（审查 S05b：不然它把剩下的照片照样一张张发给 Ollama、结果全扔），
        // 阈值防抖里还没写的那一次写掉（S05e）。见 prepareForQuit。
        quitTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.prepareForQuit() }
        }
        loadSessionsIndex()
        // Reopen the most recent shoot so relaunching the app doesn't lose context.
        if let last = recentSessions.first {
            switchSession(to: URL(fileURLWithPath: last.path))
        } else {
            loadThresholds()
            loadOverrides()
            loadClientPicks()
            loadClientNotes()
            loadXMPState()
            loadBodyOffsets()
            loadResults()
            applyThresholds()
        }
    }

    // MARK: - Folder access persistence

    /// Folder currently held open via a resolved security-scoped bookmark.
    /// In this non-sandboxed build start/stop are harmless no-ops, but the
    /// bookmarks make folder access survive a future sandboxed/notarized build
    /// and folder renames today.
    private var accessedFolder: URL?

    /// The key naming the open session's directory, and the path it was derived
    /// from. Both are pinned by switchSession and must never be recomputed from
    /// `photoDir` — that one tracks renames, these must not.
    private var currentSessionKey = "default"
    private var currentSessionPath = ""

    /// 最近一次 switchSession（返回 true 的那次）打开的不是给的那个文件夹，而是按原路径认出来的、已经改名 / 挪走了的那一场
    /// （红条说了「现在是另一个文件夹」；或者书签解析不到、给的文件夹里的照片对不上这一场，按 manifest 记的位置开的）：
    /// 这里是那一场的照片现在（记）在哪；nil = 打开的就是给的文件夹。调用方据此别接着
    /// 「分析新文件夹」—— runAnalysis 分析的会是挪走的那一场（全部复用、红条被清掉），给的文件夹里新导进来的照片照样没人管（审查）。
    /// switchSession 返回 true 以后马上读才有意义。
    private(set) var lastSwitchOpenedElsewhere: URL?

    /// 这一场开在存储卡上（审查 S07）：移废片、写 XMP、高 ISO 复制、导出到卡上都挡住，批量页顶上叫人先导入这张卡。
    /// switchSession 里算（主线程；CardImporter.cardSession 只对照片文件夹本身取卷属性，不读卷根），没打开场次时是 .no。
    @Published private(set) var cardSession: CardSessionCheck = .no
    var isCardSession: Bool { cardSession.blocksWrites }

    /// 卡上不做的写操作给 lastError 的一句话；nil = 不是卡，照常做。
    func cardWriteRefusal(_ what: String) -> String? {
        guard cardSession.blocksWrites else { return nil }
        return "\(cardSession.subject)：\(what)。先导入这张卡（文件夹菜单「从存储卡导入…」），在导入后的文件夹里再做"
    }

    /// 导出目标在这张卡上（或者说不清、像是在卡上）：给 lastError 的一句话；nil = 照常导。
    func cardDestinationRefusal(_ folder: URL) -> String? {
        guard cardSession.contains(folder, photoDir: photoDir) else { return nil }
        return "导出目标在\(cardSession.label)上：卡上的东西一个不动，请选一个不在卡上的文件夹（或者先导入这张卡）"
    }

    nonisolated private static func makeBookmark(for url: URL) -> Data? {
        (try? url.bookmarkData(options: .withSecurityScope,
                               includingResourceValuesForKeys: nil, relativeTo: nil))
            ?? (try? url.bookmarkData())
    }

    /// Swap security-scoped access from the previous folder to this one, using
    /// the stored bookmark when there is one. Returns the resolved URL (tracks
    /// a folder that was renamed/moved since last time); falls back to the
    /// given URL when no bookmark exists or resolution fails.
    /// `followBookmark: false`（实时桥的 app_open_session）：不解析 bookmark，原样用给的路径 —— 文件夹被挪进
    /// 桌面 / 外置盘以后，bookmark 会把 app 带到那里去读，绕过 AI 那一侧只按字符串做的受保护位置检查（§10.4）。
    /// `followed`：书签真的解析出来了（没书签、解析不到 = false，给的路径是原样退回来的 —— 那上面是什么没人核对过）。
    private func restoreAccess(to folder: URL, followBookmark: Bool = true) -> (url: URL, followed: Bool) {
        accessedFolder?.stopAccessingSecurityScopedResource()
        accessedFolder = nil
        guard followBookmark, let bookmark = recentSessions
            .first(where: { $0.key == Self.sessionKey(for: folder) })?.bookmark else { return (folder, false) }
        var stale = false
        let resolved = (try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope,
                                 relativeTo: nil, bookmarkDataIsStale: &stale))
            ?? (try? URL(resolvingBookmarkData: bookmark, relativeTo: nil, bookmarkDataIsStale: &stale))
        guard let resolved else { return (folder, false) }
        if resolved.startAccessingSecurityScopedResource() {
            accessedFolder = resolved
        }
        return (resolved, true)
    }

    /// 认回挪了的文件夹（审查 S04 第一步）：`givenKey`（按新路径算的 key）下还没有分析结果时，看「最近场次」里哪一条的
    /// 书签解析到的就是 `folder` —— 同一个卷里改了名、挪了位置，卷名从「T7」变成「T7 1」。按设备号 + inode 比，不按字符串。
    /// 只解析和 `folder` 同一个卷的书签（书签里记着卷 UUID，不碰文件系统就读得到）：别的卷（没挂上的网络盘）一个都不解析，
    /// 主线程上不会等；解析也不弹框、不去挂载。拷贝出来的副本认不回来（书签先认路径，原来的文件夹还在就解析到原来那个），
    /// 那是第二步（跨卷指纹匹配）的事。旧场次没有 manifest 的不认（没东西可沿用）。
    private func movedSessionEntry(for folder: URL, givenKey: String) -> SessionEntry? {
        let fm = FileManager.default
        let sessions = dataDir.appendingPathComponent("sessions")
        func hasManifest(_ key: String) -> Bool {
            fm.fileExists(atPath: sessions.appendingPathComponent(key).appendingPathComponent("manifest.json").path)
        }
        guard !hasManifest(givenKey), let target = SessionLocation.identity(folder.path) else { return nil }
        let volume = SessionLocation.volumeUUID(of: folder)
        func pointsHere(_ entry: SessionEntry) -> Bool {
            guard let bookmark = entry.bookmark, hasManifest(entry.key),
                  SessionLocation.bookmarkVolumeUUID(bookmark) == volume,
                  let resolved = SessionLocation.resolveQuietly(bookmark) else { return false }
            return SessionLocation.identity(resolved.path) == target
        }
        for entry in recentSessions where entry.key != givenKey {
            if pointsHere(entry) { return entry }
        }
        // 掉出「最近场次」的：另存的全量书签里找，判据和上面一样。隔得久了，那个文件夹可能早换了内容（固定的工作文件夹
        // 反复用），再抽查一遍照片还对得上才认。
        let listed = Set(recentSessions.map(\.key))
        for entry in SessionBookmarks.load(dataDir: dataDir) where entry.key != givenKey && !listed.contains(entry.key) {
            guard pointsHere(entry),
                  SessionLocation.relocationCheck(sessionDir: sessions.appendingPathComponent(entry.key),
                                                  under: folder)?.accepted == true else { continue }
            return entry
        }
        return nil
    }

    /// Point the store at the session for this folder: existing results load
    /// instantly (no re-analysis); a new folder starts empty until 开始分析.
    /// `followBookmark` 只有实时桥传 false（见 restoreAccess）：挪走了的文件夹就照常提示「照片文件夹已不存在」。
    /// 返回 false = 没切（正在处理中，或者这一场还有改动没存上）：调用方别接着「分析新文件夹」「报已打开」。
    @discardableResult
    func switchSession(to folder: URL, followBookmark: Bool = true) -> Bool {
        // 处理中切换会把 A 的流式结果灌进 B 的网格（同名文件还会顶掉 B 的行），
        // 而 isRunning 永远停在 true —— 之后 runAnalysis 的 guard 让“重新分析”
        // 静默失效，用户点了毫无反应。先取消，再切。
        guard !isRunning else {
            lastError = "正在处理中，先点“取消”再切换文件夹"
            return false
        }
        // 判决、客户选中、对时还有没存上的（盘满了）：再写一次，还不行就不切（审查 S01）。
        guard persistBeforeLeaving("切场次") else { return false }
        let access = restoreAccess(to: folder, followBookmark: followBookmark)
        let resolved = access.url
        // 给的文件夹自己在，书签却把它带到了另一个文件夹（审查）：这一场认回 / 重新定位以后登记的还是原路径、书签指着新位置，
        // 原路径上后来又有了一个新文件夹（同一天第二次导卡、建了同名文件夹）。key 是原路径的哈希，按原路径打开都会认成原来
        // 那一场 —— 照旧打开它，但说清楚，别让人以为新文件夹已经打开、分析过了。按设备号 + inode 比（同一个文件夹换了写法、
        // 经过符号链接的不算）。
        var carriedAway: URL?
        if followBookmark, resolved.path != folder.path, let given = SessionLocation.identity(folder.path),
           let target = SessionLocation.identity(resolved.path), given != target {
            carriedAway = resolved
        }
        lastSwitchOpenedElsewhere = carriedAway
        // 认回挪了的文件夹（审查 S04 第一步）：这个路径还没有分析结果，「最近场次」里却有一条的书签解析到的就是它（同卷改名 /
        // 挪动、卷名变「T7 1」以后从「选择文件夹…」或拖进来打开的）—— 沿用那一条的 key 和 path，和从菜单点一个改了名的
        // 文件夹同一个样子，不再开一个空场次整场重分析。实时桥（followBookmark: false）不认：它就是要只按字符串走。
        let moved = followBookmark ? movedSessionEntry(for: resolved, givenKey: Self.sessionKey(for: folder)) : nil
        photoDir = resolved
        // Session key from the URL the caller had (the recents entry's path):
        // keeps existing results reachable even if the bookmark resolved the
        // folder to a renamed location. It is PINNED for as long as this session
        // is open — recomputing it from `photoDir` (the resolved, possibly
        // renamed path) made runAnalysis write into sessions/<old key> while the
        // index recorded <new key>: results vanished and were later pruned.
        currentSessionKey = moved?.key ?? Self.sessionKey(for: folder)
        currentSessionPath = moved?.path ?? folder.path
        sessionDir = dataDir.appendingPathComponent("sessions/\(currentSessionKey)")
        try? FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        // 是不是开在存储卡上（审查 S07）：路径里没有 DCIM、下面也没有 DCIM 的只多一次 stat，不读卷属性。
        cardSession = CardImporter.cardSession(for: resolved)
        overrides = [:]
        acceptedIDs = []
        overrideUndoStack = []
        reasonFilter = nil
        borderlineFilter = false
        chapterFilter = nil
        clientPickFilter = false
        // 判决筛选也要跟着清：留着"只看废片"切到新场次，网格里只有废片，
        // 看起来像是"照片少了一大半"。
        verdictFilter = nil
        lastError = nil
        // 照片文件夹挪过（书签跟到了新位置、上面认回了旧场次、「重新定位文件夹…」）：manifest 里的照片路径先改到现在的位置
        // 再读 —— 不然移废片、写 XMP、导出都按旧路径走（审查 S04）。实时桥不跟书签，也不改。
        // 书签解析不到（挪去的外接盘拔了）、也不是上面认回的：给的文件夹没人核对过，先抽查是不是这一场的照片再改（审查）。
        let verifyRebase = !access.followed && moved == nil
        // manifest.json 打开一场只解析一遍（优化分析 NP6）：以前 rebaseManifest 先整份 JSONSerialization 一遍才比出 photo_dir 没变
        // （没挪过的场次每次都白解）、loadResults 再解一遍、有对不上照片的键时 remapOrphanKeys 第三遍（3000 张一遍几十毫秒）。
        // 现在先按 loadResults 的结构读一遍、三处共用；真改了路径（挪过的场次）rebaseManifest 照旧自己解、写，写完再读一遍。
        var manifest = Self.readManifest(in: sessionDir)
        let rebase = followBookmark
            ? SessionLocation.rebaseManifest(in: sessionDir, to: resolved, verify: verifyRebase, recorded: manifest?.photoDir)
            : (rebase: nil, failed: false)
        if let r = rebase.rebase, r.rows > 0 { manifest = Self.readManifest(in: sessionDir) }
        // 对不上（原路径上是新导的一张卡、同名不同片）：这一场不认它 —— 照片文件夹按 manifest 记的位置算（现在打不开），重新分析、
        // 导出、移废片、写 XMP 都落不到给的文件夹里；touchSessionIndex 给打不开的位置建不了书签，原来指着那块盘的书签留着。
        let refusedFrom: String? = rebase.rebase?.refused != nil ? rebase.rebase?.from : nil
        if let refusedFrom {
            let recorded = URL(fileURLWithPath: refusedFrom)
            photoDir = recorded
            cardSession = CardImporter.cardSession(for: recorded)
            lastSwitchOpenedElsewhere = recorded
        }
        loadReviewPosition()
        loadThresholds()
        loadOverrides()
        loadAIOverrides()
        loadClientPicks()
        loadClientNotes()
        loadXMPState()
        loadBodyOffsets()
        loadResults(manifest: manifest)
        remapOrphanKeys(manifest: manifest)
        recheckForeignSidecars()
        applyThresholds()
        // Cached results load happily from a folder that no longer exists — say
        // so up front instead of letting 导出/分析 fail silently later.
        if !FileManager.default.fileExists(atPath: resolved.path) {
            lastError = "「\(folder.lastPathComponent)」的照片文件夹已不存在 (被删除、改名或所在硬盘未挂载)。" +
                        "下面是上次分析的缓存结果，重新分析/导出/写 XMP 都会失败。" +
                        "文件夹挪到了别处的，在文件夹菜单「重新定位文件夹…」里指给它现在的位置"
        } else if rebase.failed {
            lastError = "这一场的照片文件夹挪过，可 manifest.json 写不进去、照片路径没改过来：先别移废片、写 XMP（会按旧位置找）"
        } else if let r = rebase.rebase, r.untouched {
            // 一行都没换过去（照片路径和 photo_dir 的写法怎么都对不上）：manifest 原样没动，下次打开再试，不说「已改好」。
            lastError = "这一场的照片文件夹挪过（原来在 \(CardImporter.displayPath(URL(fileURLWithPath: r.from)))），" +
                        "可 manifest.json 里的 \(r.unmatched) 张照片路径都对不上原来记的文件夹，没改过来：" +
                        "先别移废片、写 XMP（会按旧位置找）"
        } else if let r = rebase.rebase, let check = r.refused {
            // 书签解析不到、给的文件夹里的照片对不上这一场（上面 refusedFrom）：照片文件夹按记的位置算，说清楚为什么没认它。
            let recorded = URL(fileURLWithPath: r.from)
            let reachable = FileManager.default.fileExists(atPath: recorded.path)
            let detail = check.found == 0 ? "按原来的子文件夹和文件名一张都没找到"
                : "抽查了 \(check.sampled) 张，按原来的子文件夹和文件名找到 \(check.found) 张，只有 \(check.matched) 张是同一个文件"
            let whereNow = reachable ? "，打开的是那里的这一场"
                : "，现在打不开（盘没插上，或者删了、挪走了），下面是上次分析的缓存结果"
            let next = reachable ? ""
                : "盘插回去再打开这一场；照片挪到了别处的，用文件夹菜单「重新定位文件夹…」指给它。"
            lastError = "「\(CardImporter.displayPath(folder))」里的不是这一场的照片（\(detail)），照片路径没改到这里：" +
                        "这一场的照片记在 \(CardImporter.displayPath(recorded))\(whereNow)。" +
                        "重新分析、移废片、写 XMP 都不会碰「\(folder.lastPathComponent)」里的照片。" + next +
                        "要分析「\(folder.lastPathComponent)」，先在访达里给它改个名再打开"
        } else if let carriedAway {
            lastError = "「\(CardImporter.displayPath(folder))」现在是另一个文件夹：原来在这里的那一场已经改名 / 挪到了 " +
                        "\(CardImporter.displayPath(carriedAway))，打开的是那一场（判决、人工改判都在）。" +
                        "要分析新的这个文件夹，先在访达里给它改个名再打开 —— 按原来的名字打开都会认成原来那一场"
        } else if previewsPruned {
            lastError = "这一场的预览图已清理省空间（掉出了最近 15 场，或者从「移除历史记录」里移除过），判决和人工改判都还在。" +
                        "点「重新分析」补回预览：没变的照片只重做预览，人工改判不会动"
        }
        // 照片路径真的改过来了（或者不用改）才说「接上了」「已改到现在的位置」；只改了一部分的说没改的有几张。
        let pathsFixed = !rebase.failed && !(rebase.rebase?.untouched ?? false) && refusedFrom == nil
        let unmatchedRows: Int = rebase.rebase?.unmatched ?? 0
        let leftOver: String = (pathsFixed && unmatchedRows > 0) ? "（另有 \(unmatchedRows) 张的路径不在原来记的文件夹下面，没改）" : ""
        noteUnfinishedAnalysis()  // 上次分析没跑完（崩溃、强退）：开跑时写的标记还在（QuitSafety.swift）
        if let moved {
            progressText = pathsFixed
                ? "认出了「\(moved.name)」那一场：同一个文件夹改了名或挪了位置，判决、人工改判、客户选中、拼图都接上了" + leftOver
                : "认出了「\(moved.name)」那一场（同一个文件夹改了名或挪了位置）"
        } else if let from = rebase.rebase?.from, pathsFixed {
            progressText = "这一场的照片文件夹挪过（原来在 \(CardImporter.displayPath(URL(fileURLWithPath: from)))），照片路径已改到现在的位置" + leftOver
        }
        // Register a session that HAS cached results as soon as it's opened, not
        // just after an analysis: pruneOrphanedSessions clears the previews of
        // every sessions/<key> missing from this index (it used to delete the
        // whole dir, overrides.json included), so a session that was only ever
        // opened would lose its previews the next time any other folder was analyzed.
        // Empty ones stay out — a mistaken pick shouldn't land in the menu
        // forever, or push the oldest real session (and its previews) out at the 15 cap.
        if !items.isEmpty { touchSessionIndex() }
        refreshSessionAvailability()
        postResultsChanged(previewsChanged: false)
        // 实时桥开的不读原图（原图在受保护位置时会弹授权框）；人回到 app 时照样比。
        if followBookmark && refreshesSourcesOnOpen { refreshReplacedSources() }
        return true
    }

    /// 打开场次时要不要顺手比一遍原图。命令行跑完就退、完成摘要打在 progressText 上，不在后台掺和
    /// （拼图导出自己在开工前比）；自检要验这一条时自己打开。
    var refreshesSourcesOnOpen = !AppRuntime.headless
    /// 打开场次、回到 app 时在后台跑的那一遍（自检可以等它）。
    private(set) var sourceRefresh: Task<Void, Never>?
    private var sourceRefreshDir: URL?
    /// 那一遍跑完了没有。
    var sourceRefreshDone: Bool { sourceRefreshDir == nil }

    /// 分析之后原图被同名覆盖保存过（修图存回）：按现在的文件重做预览（SourceRefresh），网格、拼图、水印页跟着换，
    /// 状态栏说一句。判决、指标不动。没变的照片只 stat 一次。分析中不做（它自己会重做）。
    func refreshReplacedSources() {
        guard !isRunning, !items.isEmpty, sourceRefreshDir != sessionDir else { return }
        let photos = items.map { SourceRefresh.Photo(id: $0.id, source: $0.decodePath, preview: $0.previewPath) }
        let dir = sessionDir
        sourceRefreshDir = dir
        let before = progressText
        sourceRefresh = Task { [weak self] in
            let outcome = await Task.detached(priority: .utility) { SourceRefresh.run(photos, sessionDir: dir) }.value
            guard let self else { return }
            if self.sourceRefreshDir == dir { self.sourceRefreshDir = nil }
            SourceRefresh.announce(outcome)
            guard self.sessionDir == dir, !self.isRunning, let note = SourceRefresh.notice(outcome) else { return }
            // 这中间别的操作写过状态栏（写 XMP、复制之类的完成摘要）：接在后面，别盖掉。
            let current = self.progressText
            self.progressText = current == before || current.isEmpty ? note : current + "；" + note
        }
    }

    /// One notification for "results on disk changed". `previewsChanged` is
    /// true only after an analysis rewrote previews/*.jpg — that is the only
    /// case the thumbnail caches must be dropped (they used to be wiped on
    /// every session switch, VLM pass and trash run, re-decoding everything).
    /// `stalePaths`：要清的那几张的预览、原图路径（ThumbCache.invalidate(paths:)）；previewsChanged = true 时才有。
    private func postResultsChanged(previewsChanged: Bool, stalePaths: [String] = []) {
        var info: [String: Any] = ["dir": sessionDir, "previewsChanged": previewsChanged]
        if previewsChanged { info["stalePaths"] = stalePaths }
        NotificationCenter.default.post(name: .analysisDidFinish, object: nil, userInfo: info)
    }

    /// 分析收尾要清缓存的路径（纯函数，`--ux-selftest` 直接测）：分析前就在网格里、这一次又写了预览图的照片，
    /// 它们的预览和原图路径（原图改过才会重新分析，100% 原图、大图解码都是旧的）。新拷进来的照片以前没有缓存，
    /// 不用清；原样复用的一张不清。`before` 是分析开始时网格里每张的 [预览路径, 原图路径]。
    nonisolated static func stalePreviewPaths(before: [String: [String]], written: [String]) -> [String] {
        written.flatMap { before[$0] ?? [] }
    }

    // MARK: - 旧 id 留下的孤儿键（已中招场次的回配，审查 S03）

    /// manifest 里的每一张（photos 和 photos_without_results）：id 和 raw_path、decode_path（有的才列，先 raw 后 decode），
    /// 外加记的 photo_dir。`manifest` 是按 loadResults 的结构读好的；nil（读不到、解不开）就照以前按字典读一遍 —— 某一行缺了
    /// loadResults 要的字段时它解不开，以前这里照样能认。都读不到 = nil。
    private static func manifestRows(_ manifest: Manifest?,
                                     sessionDir: URL) -> (rows: [(id: String, paths: [String])], photoDir: String?)? {
        if let manifest {
            var rows = manifest.photos.map { ($0.id, [$0.rawPath] + ($0.decodePath.map { [$0] } ?? [])) }
            // photos 里解不开的那几行（EC-03）也是照片：它们的键不算孤儿。
            for row in manifest.undecodableRows + (manifest.photosWithoutResults ?? []) {
                guard let id = row.id else { continue }
                rows.append((id, [row.rawPath, row.decodePath].compactMap { $0 }))
            }
            return (rows, manifest.photoDir)
        }
        let manifestURL = sessionDir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let analyzed = JSONRows.objects(json["photos"]) else { return nil }
        let dicts = analyzed + (JSONRows.objects(json[ImageLoader.PreviousIDs.idOnlyKey]) ?? [])
        let rows = dicts.compactMap { row -> (id: String, paths: [String])? in
            guard let id = row["id"] as? String else { return nil }
            return (id, ["raw_path", "decode_path"].compactMap { row[$0] as? String })
        }
        return (rows, json["photo_dir"] as? String)
    }

    /// 老版本只看「这一次」有没有撞名来起名：两个子文件夹里各有一张 DSC_0001，移走一张、重新分析以后，留下那张从
    /// 仪式_DSC_0001 变成 DSC_0001，改判、客户选中、XMP 记录还挂在 仪式_DSC_0001 上，对不上任何照片（现在 id 沿用
    /// 上一次的，不会再这样变；可已经变过的不会自己回来）。打开场次时（switchSession 读完以后）对一遍：
    /// overrides（连同 accepted、AI 出处）、client_picks、client_notes、xmp_state 里对不上任何照片的键，只认带文件夹的 ——
    /// 照片相对拍摄根目录的路径去掉扩展名、各级用 _ 连（老规矩撞名时起的就是它；多出来的单张再带 _扩展名）——
    /// 全场只有一张照片拼得出它、这张在那份表里自己还没有记录，才挪过去，记日志。裸文件名的不认（是删掉的那张的，
    /// 还是剩下这张的，分不出来）；对上几张的、两个旧键对上同一张的、目标已经有记录的都原样留着，不猜。
    /// 挪完键就对上了，再打开什么也不做，不用另记标记；平常没有对不上的键，不读盘。
    private func remapOrphanKeys(manifest: Manifest?) {
        let itemIDs = Set(items.map(\.id))
        var keys = Set(overrides.keys).union(clientPicks).union(clientNotes.keys)
        if let state = xmpState {
            keys.formUnion(state.marks.keys)
            keys.formUnion(state.foreign)
            keys.formUnion(state.sharedSidecar ?? [])
        }
        guard keys.contains(where: { !itemIDs.contains($0) }) else { return }
        // 照片以 manifest 为准：没有 layer1 结果的那几行、这一次没分析成的（photos_without_results：取消时没轮到、
        // 解码失败）也是照片 —— 它们的键不算孤儿，它们的路径也算候选（不然那张的旧键会被挪到同一个位置上的别的文件）。
        // manifest 是 switchSession 读好的那一份（NP6，不再自己解）；按 loadResults 的结构解不开的才照旧按字典读一遍。
        guard let listed = Self.manifestRows(manifest, sessionDir: sessionDir) else { return }
        let rows = listed.rows
        let photoIDs = Set(rows.map(\.id))
        let orphans = keys.subtracting(photoIDs)
        guard !orphans.isEmpty else { return }

        // 带文件夹的旧 id → 拼得出它的照片。路径先相对 manifest 的 photo_dir（上一次分析起名时的根目录），再相对现在的。
        var roots: [String] = []
        if let old = listed.photoDir, !old.isEmpty { roots.append(old) }
        if let dir = photoDir { roots.append(dir.path) }
        let relativizer = ImageLoader.PathRelativizer(roots: roots)
        var owners: [String: Set<String>] = [:]
        for row in rows {
            let id = row.id
            for path in row.paths {
                guard let rel = relativizer.relative(path) else { continue }
                let parts = ImageLoader.PathRelativizer.dropExtension(rel).split(separator: "/")
                guard parts.count >= 2 else { continue }
                let scoped = parts.joined(separator: "_")
                owners[scoped, default: []].insert(id)
                let ext = (rel as NSString).pathExtension.lowercased()
                if !ext.isEmpty, id.hasSuffix("_" + ext) { owners[scoped + "_" + ext, default: []].insert(id) }
            }
        }
        var moves: [String: String] = [:]
        for key in orphans {
            guard let found = owners[key], found.count == 1, let id = found.first else { continue }
            moves[key] = id
        }
        let perTarget = Dictionary(grouping: moves.values, by: { $0 }).mapValues(\.count)
        moves = moves.filter { perTarget[$0.value] == 1 }

        var newOverrides = overrides, newAccepted = acceptedIDs, newAI = aiOverrides
        var newPicks = clientPicks, newNotes = clientNotes
        var newXMP = xmpState
        var movedOverrides = false, movedAI = false, movedPicks = false, movedNotes = false, movedXMP = false
        var log: [String] = []
        for (old, new) in moves.sorted(by: { $0.key < $1.key }) {
            var what: [String] = []
            if !persistRefused.contains(.overrides), let verdict = newOverrides[old], newOverrides[new] == nil {
                newOverrides[old] = nil
                newOverrides[new] = verdict
                if newAccepted.remove(old) != nil { newAccepted.insert(new) }
                if let mark = newAI.removeValue(forKey: old) {
                    newAI[new] = mark
                    movedAI = true
                }
                movedOverrides = true
                what.append("改判")
            }
            if !persistRefused.contains(.clientPicks), newPicks.contains(old), !newPicks.contains(new) {
                newPicks.remove(old)
                newPicks.insert(new)
                movedPicks = true
                what.append("客户选中")
            }
            if !writeRefused(.clientNotes), let note = newNotes[old], newNotes[new] == nil {
                newNotes[old] = nil
                newNotes[new] = note
                movedNotes = true
                what.append("客户备注")
            }
            if var state = newXMP {
                var touched = false
                if let mark = state.marks[old], state.marks[new] == nil {
                    state.marks[old] = nil
                    state.marks[new] = mark
                    touched = true
                }
                if state.foreign.contains(old), !state.foreign.contains(new) {
                    state.foreign.remove(old)
                    state.foreign.insert(new)
                    touched = true
                }
                if var shared = state.sharedSidecar, shared.contains(old), !shared.contains(new) {
                    shared.remove(old)
                    shared.insert(new)
                    state.sharedSidecar = shared
                    touched = true
                }
                if touched {
                    newXMP = state
                    movedXMP = true
                    what.append("XMP 记录")
                }
            }
            if !what.isEmpty { log.append("\(old) → \(new)（\(what.joined(separator: "、"))）") }
        }
        let summary = "场次 \(currentSessionKey)：对不上照片的键 \(orphans.count) 个，按路径对回 \(log.count) 个"
        guard !log.isEmpty else {
            SessionFiles.log.info("\(summary, privacy: .public)，都原样留着")
            return
        }
        let detail = log.joined(separator: "；")
        SessionFiles.log.notice("\(summary, privacy: .public)：\(detail, privacy: .public)")

        if movedOverrides {
            overrides = newOverrides
            acceptedIDs = newAccepted
            saveOverrides()
        }
        if movedAI {
            aiOverrides = newAI
            saveAIOverrides()
        }
        if movedPicks {
            clientPicks = newPicks
            saveClientPicks()
        }
        if movedNotes {
            clientNotes = newNotes
            saveClientNotes()
        }
        if movedXMP, let state = newXMP {
            // 不走 saveXMPState：它会把 foreignRechecked 记成已复查，switchSession 接着的 recheckForeignSidecars 就不查了。
            xmpState = state
            backupOnce(xmpStatePath)
            writeXMPState(state)
        }
    }

    /// Register a session written outside the GUI (the `--analyze` CLI path) so
    /// pruneOrphanedSessions treats it as live instead of clearing its previews
    /// the next time the app analyzes anything.
    /// 读的时候和 app 一样一条一条解（SessionsIndexFile，审查 S02c：以前 `?? []` 再整份覆盖，一条坏了全没）：
    /// 读不懂的那几条原样留着；整份解不开的先挪成 sessions.corrupt-<时间>.json；读不出来的不写。
    nonisolated static func registerSession(dataDir: URL, folder: URL, photoCount: Int) {
        let indexPath = dataDir.appendingPathComponent("sessions.json")
        let key = sessionKey(for: folder)
        func say(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
        var index = SessionsIndexFile()
        if FileManager.default.fileExists(atPath: indexPath.path) {
            guard let data = try? Data(contentsOf: indexPath) else {
                say("sessions.json 读不出来：这一场没登记进「最近场次」（没改写它）")
                return
            }
            if let decoded = SessionsIndexFile.decode(data) {
                index = decoded
            } else if let moved = SessionFiles.moveAside(indexPath) {
                say("sessions.json 解不开，原件已挪成 \(moved.lastPathComponent)，重新建一份")
            } else {
                say("sessions.json 解不开、也挪不开：这一场没登记进「最近场次」（没改写它）")
                return
            }
        }
        index.entries.removeAll { $0.key == key }
        index.unknown.removeAll { $0.key == key }
        index.entries.insert(SessionEntry(
            key: key, path: folder.standardizedFileURL.path, name: folder.lastPathComponent,
            lastAnalyzed: ISO8601DateFormatter().string(from: Date()),
            photoCount: photoCount,
            bookmark: makeBookmark(for: folder)
        ), at: 0)
        SessionBookmarks.record(index.entries, dataDir: dataDir)
        index.entries = Array(index.entries.prefix(15))
        if let data = try? index.encoded() { SessionFiles.writeLogged(data, to: indexPath) }
    }

    /// sessions.json 这次启动没读全（整份解不开、读不出来）：哪些场次还在菜单里不知道，pruneOrphanedSessions 这次
    /// 启动不跑 —— 跑了就是把它们全当成掉出了菜单，删掉十几场的预览（审查 S02c，最要紧的一条）。
    private var pruneDisabled = false
    /// sessions.json 在、却读不出来（或者解不开又挪不开）：这次启动不改写它。
    private var sessionsIndexReadOnly = false
    /// sessions.json 里读不懂的那几条：原样写回去，不进菜单，它们的场次也不清预览。
    private var sessionsIndexUnknown: [SessionsIndexFile.Unknown] = []

    private func loadSessionsIndex() {
        guard FileManager.default.fileExists(atPath: sessionsIndexPath.path) else { return }
        let stillThere = "这次「最近场次」是空的（判决、拼图都还在各场次里，从「选择文件夹…」打开那个文件夹就回来），" +
                         "这次启动不清旧场次的预览"
        guard let data = try? Data(contentsOf: sessionsIndexPath) else {
            pruneDisabled = true
            sessionsIndexReadOnly = true
            addDataNotice("「最近场次」的索引 sessions.json 读不出来：" + stillThere + "，也不改写它（文件在 \(dataDir.path)）")
            return
        }
        guard let index = SessionsIndexFile.decode(data) else {
            pruneDisabled = true
            if let moved = SessionFiles.moveAside(sessionsIndexPath) {
                addDataNotice("「最近场次」的索引 sessions.json 解不开（被手改过或写坏了），原件已挪成 \(moved.lastPathComponent)：" +
                              stillThere + "（文件在 \(dataDir.path)）")
            } else {
                sessionsIndexReadOnly = true
                addDataNotice("「最近场次」的索引 sessions.json 解不开、也挪不开：" + stillThere + "，也不改写它（文件在 \(dataDir.path)）")
            }
            return
        }
        // 同样封顶 15：写入端一直在截断，读取端不截断的话，一个手改过的
        // sessions.json 就能让菜单无限长下去。
        recentSessions = Array(index.entries.prefix(15))
        sessionsIndexUnknown = index.unknown
        if index.dropped > 0 {
            SessionFiles.log.notice("sessions.json 里 \(index.dropped) 条认不出是哪一场（null、{}、没有 key 也没有 path）：丢掉，下次写索引时就没了")
        }
        let recoverable = index.unknown.filter { $0.key != nil }.count
        if recoverable > 0 {
            let folders = index.unknownFoldersText.map { "（\($0)）" } ?? ""
            addDataNotice("「最近场次」的索引 sessions.json 里有 \(recoverable) 条读不懂（可能被手改过），原样留在文件里：" +
                          "这几场不进菜单、预览也不清，从「选择文件夹…」重新打开那个文件夹\(folders)就回来")
        }
        refreshSessionAvailability()
    }

    private func saveSessionsIndex() {
        guard !sessionsIndexReadOnly else { return }
        let index = SessionsIndexFile(entries: recentSessions, unknown: sessionsIndexUnknown)
        // 写不上只记日志：丢的是菜单里的一条，判决都在场次目录里（审查 S01）。
        if let data = try? index.encoded() { SessionFiles.writeLogged(data, to: sessionsIndexPath) }
    }

    /// 写之前重读一遍盘上的、按 key 合进来（审查 S02c）：GUI 开着时命令行 --analyze 登记的那一场，不被这次整份覆盖、
    /// 紧接着清掉预览。只在 touchSessionIndex 里合并（命令行那边是 registerSession 自己重读）：放进 saveSessionsIndex
    /// 的话，「移除」「全部清除」刚从内存里删掉的又会从盘上合并回来。
    private func mergeSessionsIndexFromDisk() {
        guard !sessionsIndexReadOnly, let data = try? Data(contentsOf: sessionsIndexPath),
              let disk = SessionsIndexFile.decode(data) else { return }
        for unknown in disk.unknown where !sessionsIndexUnknown.contains(unknown) {
            sessionsIndexUnknown.append(unknown)
        }
        let known = Set(recentSessions.map(\.key))
        let extra = disk.entries.filter { !known.contains($0.key) }
        guard !extra.isEmpty else { return }
        // 按最近一次打开 / 分析的时间排（内存里本来就是这个顺序；ISO 8601 的 UTC 时间按字符串比就对），一样的保持原顺序。
        let merged = (recentSessions + extra).enumerated().sorted { a, b in
            if a.element.lastAnalyzed != b.element.lastAnalyzed { return a.element.lastAnalyzed > b.element.lastAnalyzed }
            return a.offset < b.offset
        }
        recentSessions = merged.map(\.element)
    }

    private func touchSessionIndex() {
        guard let folder = photoDir, !currentSessionPath.isEmpty else { return }
        mergeSessionsIndexFromDisk()
        // The PINNED key/path from switchSession, never recomputed from the
        // resolved folder — see the comment there. `name` does follow the
        // resolved folder so a renamed shoot shows its new name in the menu.
        let key = currentSessionKey
        // 读不懂的那一条（如果是这一场的）被下面这条新的取代。
        sessionsIndexUnknown.removeAll { $0.key == key }
        // Fresh bookmark while we demonstrably have access; keep the old one if
        // creation fails (shouldn't, but a stale bookmark beats none).
        let bookmark = Self.makeBookmark(for: folder)
            ?? recentSessions.first(where: { $0.key == key })?.bookmark
        var entries = recentSessions.filter { $0.key != key }
        entries.insert(SessionEntry(
            key: key, path: currentSessionPath, name: folder.lastPathComponent,
            lastAnalyzed: ISO8601DateFormatter().string(from: Date()),
            photoCount: items.count,
            bookmark: bookmark
        ), at: 0)
        // 截断之前整份记进全量书签（第 16 场掉出菜单以后改了名也找得回来）。
        SessionBookmarks.record(entries, dataDir: dataDir)
        recentSessions = Array(entries.prefix(15))
        saveSessionsIndex()
        pruneOrphanedSessions()
        refreshSessionAvailability(force: true)
    }

    /// 掉出最近 15 场的场次只清预览图 —— 一场大拍摄的预览几百 MB，别的地方不会去删它。
    /// 以前是整个 sessions/<key> 删掉：人工改判 (overrides.json)、阈值、XMP 记录、审到哪、
    /// 拼图工程、VLM 结果全跟着没了，一点提示都没有（第 16 场一分析，最早那场的选片就丢了）。
    /// 现在这些 KB 级的东西一律留着：菜单只是「最近」，不是「保留期限」；重新打开那个文件夹，
    /// 判决原样回来，点「重新分析」补回预览（分析结果没变的照片只重做预览，几秒钟）。
    /// `force`：「全部清除」（用户在确认框里点过，掉出菜单的只清预览写在确认框里），sessions.json 没读全也照样清。
    private func pruneOrphanedSessions(force: Bool = false) {
        guard force || !pruneDisabled else { return }
        // sessions.json 里读不懂、原样留着的那几条也算「还在」（审查 S02c）。
        let keep = Set(recentSessions.map(\.key)).union(sessionsIndexUnknown.compactMap(\.key))
        let root = dataDir.appendingPathComponent("sessions")
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for dir in dirs
        where dir.hasDirectoryPath
            && dir.lastPathComponent != "default"
            && !keep.contains(dir.lastPathComponent) {
            Self.clearSessionCache(dir)
        }
    }

    /// 一场只清能重新生成的：预览图、拼图主体蒙版（进拼图 tab 会按需重算）。判决、客户选中、对时、拼图工程和方案
    /// 这些 KB 级的文件一律留着。掉出最近 15 场（上面）和「移除历史记录」（removeSession）都走这里。
    nonisolated private static func clearSessionCache(_ dir: URL) {
        let fm = FileManager.default
        for name in sessionCacheDirs {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
        // 什么都没剩（只打开过、从没分析过的空场次）才连目录一起删。打开时就写下的 thresholds.json 不算。
        let left = (try? fm.contentsOfDirectory(atPath: dir.path))?.filter { $0 != "thresholds.json" }
        if left?.isEmpty == true {
            try? fm.removeItem(at: dir)
        }
    }

    /// 场次目录里能删、删了能重新生成的那几样（菜单上报的「能释放多少」只算它们）。
    nonisolated static let sessionCacheDirs = ["previews", "collage_masks"]

    /// 这一场的预览图被上面清掉了（判决还在）：网格会是一片灰，得说清楚怎么补回来。
    private var previewsPruned: Bool {
        guard let first = items.first else { return false }
        return !FileManager.default.fileExists(atPath: sessionDir.appendingPathComponent("previews").path)
            && !FileManager.default.fileExists(atPath: first.previewPath)
    }

    // MARK: - Recents housekeeping

    /// Recents whose photo folder is gone from disk. Their cached verdicts still
    /// open fine (previews live in the session dir, not next to the originals),
    /// which is exactly the trap: the grid looks healthy while 分析/导出/XMP/
    /// 废纸篓/全图缩放 all fail on the missing originals. Menu greys these out.
    @Published private(set) var missingSessionKeys: Set<String> = []

    /// Bytes each cached session occupies on disk. Previews run ~190KB/photo, so
    /// a 3000-photo shoot is ~570MB and a full 15-entry menu can reach several
    /// GB — the menu showed no hint of that, and 移除/清除 were the only way to
    /// reclaim it. Measured off-main because it walks every preview directory.
    /// 只算「移除历史记录」真会删的（预览图 + 拼图蒙版，sessionCacheDirs）：判决、拼图这些小文件移除时留着，
    /// 算进去菜单报的数就和实际释放的对不上。
    @Published private(set) var sessionSizes: [String: Int64] = [:]

    var totalSessionBytes: Int64 { sessionSizes.values.reduce(0, +) }

    nonisolated static func directorySize(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in e {
            let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
        }
        return total
    }

    nonisolated static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func refreshSessionSizes() {
        let root = dataDir.appendingPathComponent("sessions")
        let keys = recentSessions.map(\.key)
        Task.detached(priority: .utility) {
            var sizes: [String: Int64] = [:]
            for key in keys {
                let dir = root.appendingPathComponent(key)
                sizes[key] = Self.sessionCacheDirs.reduce(Int64(0)) { $0 + Self.directorySize(dir.appendingPathComponent($1)) }
            }
            let result = sizes
            await MainActor.run { [weak self] in self?.sessionSizes = result }
        }
    }

    /// Where this shoot's folder actually is right now: the recorded path if it
    /// still exists, else wherever the bookmark says it moved to. nil = deleted
    /// (or on an unmounted volume). A rename/move is NOT missing — the bookmark
    /// tracks it and the session key stays keyed to the original path.
    nonisolated private static func liveFolder(for entry: SessionEntry) -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: entry.path) { return URL(fileURLWithPath: entry.path) }
        guard let bookmark = entry.bookmark else { return nil }
        var stale = false
        let resolved = (try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope,
                                 relativeTo: nil, bookmarkDataIsStale: &stale))
            ?? (try? URL(resolvingBookmarkData: bookmark, relativeTo: nil, bookmarkDataIsStale: &stale))
        guard let resolved, fm.fileExists(atPath: resolved.path) else { return nil }
        return resolved
    }

    private var lastAvailabilityRefresh = Date.distantPast

    /// Recompute which recents point at folders that no longer exist. Runs off
    /// the main thread: fileExists on an unmounted network volume can block for
    /// seconds, and this fires on every app activation. Throttled so alt-tabbing
    /// back and forth doesn't re-walk 15 session directories each time.
    func refreshSessionAvailability(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastAvailabilityRefresh) > 20 else { return }
        lastAvailabilityRefresh = Date()
        let entries = recentSessions
        Task.detached(priority: .utility) {
            let missing = Set(entries.filter { Self.liveFolder(for: $0) == nil }.map(\.key))
            await MainActor.run { [weak self] in self?.missingSessionKeys = missing }
        }
        refreshSessionSizes()
    }

    /// 从菜单里拿掉一场，只清它能重新生成的缓存（预览图、拼图蒙版，和掉出最近 15 场一样走 clearSessionCache）。
    /// 人工改判、接受推荐、客户选中、确认表、机身对时、拼图工程和存着的方案都留着：重新打开这个文件夹就原样回来。
    /// 以前是整个 sessions/<key> 删掉，不确认、不进废纸篓（审查 S06）—— 想腾地方清掉一场已交付的，几周后客户回来
    /// 改相册才发现拼图、改判全没了。照片本身从来不碰。
    /// Removing the shoot that's currently open also clears the view — its
    /// previews are about to vanish, so leaving it on screen would show holes.
    func removeSession(_ entry: SessionEntry) {
        // 引擎正在往这个目录里写预览图时把目录删掉 = 分析中途报错。
        guard !isRunning else {
            lastError = "正在处理中，先点“取消”再移除历史记录"
            return
        }
        let isCurrent = photoDir != nil && currentSessionKey == entry.key
        // 移除当前这一场会清掉界面（内存里的判决跟着没了）：还有没存上的先拦住（审查 S01）。
        if isCurrent, !persistBeforeLeaving("移除这一场") { return }
        let freed = sessionSizes[entry.key]
        // 判决还留着，书签也留着：以后文件夹改了名照样找得回来。
        SessionBookmarks.record([entry], dataDir: dataDir)
        recentSessions.removeAll { $0.key == entry.key }
        saveSessionsIndex()
        if isCurrent {
            resetToNoSession()
        }
        Self.clearSessionCache(dataDir.appendingPathComponent("sessions/\(entry.key)"))
        refreshSessionAvailability(force: true)
        let size = freed.map { "（\(Self.sizeText($0))）" } ?? ""
        progressText = "已从列表移除「\(entry.name)」：清掉了预览图\(size)。判决、人工改判、客户选中、拼图和方案都还留着，" +
                       "重新打开这个文件夹就回来 (照片本身未动)"
    }

    /// 「重新定位文件夹…」（审查 S04 第一步，像 Lightroom 的 Find Missing Folder）：菜单里标着「文件夹已不存在」的一场，
    /// 指给它照片现在在哪（挪到了别的盘、卷名变了）。只换书签，key 和 path 照旧钉着（现有的 pinned-key 那一套：restoreAccess
    /// 跟着书签走到新位置，switchSession 再把 manifest 里的照片路径改过去），然后打开它。判决、人工改判、客户选中、拼图都在
    /// 场次目录里，一样不动。新位置里按原来的子文件夹和文件名找到的照片，大多数和分析时记的大小（老场次：修改时间、拍摄
    /// 时间）对不上的不换 —— 多半是选错了文件夹（SessionLocation.relocationCheck）。
    /// 返回 false = 没换（原因在 lastError）；换了书签、却没切成（这一场还有改动没存上）的也是 false，书签留着新的。
    @discardableResult
    func relocateSession(_ entry: SessionEntry, to folder: URL) -> Bool {
        guard !isRunning else {
            lastError = "正在处理中，先点“取消”再重新定位文件夹"
            return false
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            lastError = "「\(folder.lastPathComponent)」不是一个文件夹，没有重新定位"
            return false
        }
        guard let index = recentSessions.firstIndex(where: { $0.key == entry.key }) else {
            lastError = "「\(entry.name)」已经不在「最近场次」里了，没有重新定位"
            return false
        }
        let dir = dataDir.appendingPathComponent("sessions/\(entry.key)")
        // 防选错（审查）：不只看「有一张同名的」—— 同一台机身的另一场、两台同型号机身都有一堆同名文件。全场抽查、按大小
        // 和拍摄时间（大小一样的也比，定长的 RAW 大小骗得过，NR3；老场次按修改时间、拍摄时间）比，大多数对得上才换；
        // 对不上就不换，说清楚对上了几张。
        if let check = SessionLocation.relocationCheck(sessionDir: dir, under: folder), !check.accepted {
            if check.found == 0 {
                lastError = "「\(folder.lastPathComponent)」里找不到「\(entry.name)」的照片（按原来的子文件夹和文件名一张都没对上），" +
                            "没有重新定位：看看是不是选错了文件夹"
            } else {
                lastError = "「\(folder.lastPathComponent)」不像是「\(entry.name)」的照片：抽查了 \(check.sampled) 张，" +
                            "按原来的子文件夹和文件名找到 \(check.found) 张，只有 \(check.matched) 张是同一个文件，" +
                            "\(check.different) 张同名、大小或时间却不一样（多半是另一场拍摄，相机的文件名会重复），" +
                            "没有重新定位：看看是不是选错了文件夹"
            }
            return false
        }
        guard let bookmark = Self.makeBookmark(for: folder) else {
            lastError = "记不下「\(folder.lastPathComponent)」的位置（建不了书签），没有重新定位"
            return false
        }
        recentSessions[index].bookmark = bookmark
        SessionBookmarks.record([recentSessions[index]], dataDir: dataDir)
        saveSessionsIndex()
        // 这个文件夹自己也单独打开过（直接选它时新开的那一场）：两条都留在菜单里，说一声。
        let ownKey = Self.sessionKey(for: folder)
        let ownSession = ownKey != entry.key && FileManager.default.fileExists(
            atPath: dataDir.appendingPathComponent("sessions/\(ownKey)/manifest.json").path)
        guard switchSession(to: URL(fileURLWithPath: entry.path)) else { return false }
        var note = "「\(entry.name)」重新定位到 \(CardImporter.displayPath(folder))：判决、人工改判、客户选中、拼图都接着用"
        if ownSession {
            note += "（直接打开这个文件夹时另开过一场，菜单里两条都在，不要的那条从「移除历史记录」里移除）"
        }
        progressText = note
        return true
    }

    /// Empty the menu and wipe the cached sessions it listed. Originals untouched —
    /// reopening a folder just means analyzing it again.
    func clearRecentSessions() {
        guard !isRunning else {
            lastError = "正在处理中，先点“取消”再清除历史记录"
            return
        }
        let count = recentSessions.count
        let listed = recentSessions.map(\.key)
        // 当前这一场不在要删的里面（没分析过、没进菜单）又有没存上的：照切场次一样先拦住。在里面的反正整份删掉。
        if photoDir != nil, !listed.contains(currentSessionKey), !persistBeforeLeaving("清除历史记录") { return }
        recentSessions = []
        // sessions.json 里读不懂、原样留着的那几条也一起清出索引（它们不在菜单里，场次目录照下面只清预览）。
        sessionsIndexUnknown = []
        saveSessionsIndex()
        resetToNoSession()
        // 用户在确认框里点过的「全部清除」：菜单里列着的这几场整份删，判决、人工改判、客户选中、拼图和方案一起
        // （确认框里一样样写着）。只想腾空间、判决留着的，用「移除历史记录」里的单场（removeSession）。
        // 掉出菜单的更早的场次确认框里没列，不能顺手把它们的判决也删了：只清预览（pruneOrphanedSessions，
        // 这时 keep 集是空的），判决这些 KB 级的小文件照旧留着。
        for key in listed {
            try? FileManager.default.removeItem(at: dataDir.appendingPathComponent("sessions/\(key)"))
        }
        SessionBookmarks.remove(listed, dataDir: dataDir)
        pruneOrphanedSessions(force: true)
        refreshSessionAvailability(force: true)
        progressText = "已清除 \(count) 条历史记录 (照片本身未动)"
    }

    /// Back to the launch state with no shoot loaded: `sessions/default` holds
    /// no manifest, so loadResults() empties the grid.
    private func resetToNoSession() {
        accessedFolder?.stopAccessingSecurityScopedResource()
        accessedFolder = nil
        photoDir = nil
        cardSession = .no
        currentSessionKey = "default"
        currentSessionPath = ""
        sessionDir = dataDir.appendingPathComponent("sessions/default")
        overrides = [:]
        acceptedIDs = []
        overrideUndoStack = []
        reasonFilter = nil
        borderlineFilter = false
        chapterFilter = nil
        clientPickFilter = false
        verdictFilter = nil
        lastError = nil
        // 走到这里的：没有挂着的（removeSession 先拦过），或者这一场刚被「全部清除」整份删掉 —— 没存上的也就不用存了。
        persistFailures = [:]
        refusedDirty = []
        updatePersistError()
        loadReviewPosition()
        loadThresholds()
        loadOverrides()
        loadAIOverrides()
        loadClientPicks()
        loadClientNotes()
        loadXMPState()
        loadBodyOffsets()
        loadResults()
        applyThresholds()
    }

    // MARK: - Review position (续审: 3000 张分两晚审完)

    /// Last photo the user was on in 审片模式 — entering review mode with no
    /// grid focus resumes here instead of photo 1.
    private(set) var lastReviewedID: String?

    private var reviewStatePath: URL { sessionDir.appendingPathComponent("review_state.json") }

    func saveReviewPosition(_ id: String) {
        lastReviewedID = id
        if let data = try? JSONEncoder().encode(["last": id]) {
            try? data.write(to: reviewStatePath, options: .atomic)
        }
    }

    private func loadReviewPosition() {
        lastReviewedID = (try? Data(contentsOf: reviewStatePath))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }?["last"]
    }

    // MARK: - VLM server management (MiniCPM-V 4.6 via Ollama)

    /// q4 quant (the `latest` tag, 1.6GB): the user's daily machine is a fanless
    /// MacBook Air — half the weights/bandwidth of f16 runs cooler and faster,
    /// and our yes/no culling questions don't feel the quantization.
    nonisolated static let ollamaModel = "minicpm-v4.6"

    /// uv lives in the Homebrew prefix — /opt/homebrew on Apple Silicon,
    /// /usr/local on Intel Macs. Resolved once at first use.
    nonisolated static let uvExecutable: String =
        ["/opt/homebrew/bin/uv", "/usr/local/bin/uv"]
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/opt/homebrew/bin/uv"

    nonisolated func checkVLMServer() async -> Bool {
        var request = URLRequest(url: URL(string: "http://localhost:11434/api/version")!)
        request.timeoutInterval = 2
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    /// Ollama runs as a login item / menu-bar app; `open -a Ollama` starts the
    /// daemon if it's not up and is a no-op if it is.
    func startVLMServer() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", "Ollama"]
        do {
            try process.run()
            progressText = "Ollama 启动中..."
            Task { [weak self] in
                for _ in 0..<10 {
                    try? await Task.sleep(for: .seconds(1))
                    if await self?.checkVLMServer() == true {
                        self?.progressText = "本地模型已就绪 (MiniCPM-V 4.6)"
                        return
                    }
                }
                self?.lastError = "Ollama 启动超时 — 装了 Ollama.app 吗? 模型: ollama pull \(Self.ollamaModel)"
            }
        } catch {
            lastError = "启动 Ollama 失败: \(error.localizedDescription)"
        }
    }

    func cancel() {
        cancelFlag.set()
        processBox.terminate()
        progressText = "正在取消..."
    }

    /// 这一次的任务已经叫停了（退出确认框等它停下时看：排队的下一张卡开始导会换一面新的旗子，要再叫停一次）。
    var cancelRequested: Bool { cancelFlag.isSet }

    // MARK: 退出（审查 S05b / S05e）

    private var quitTerminateObserver: NSObjectProtocol?
    /// 阈值防抖里排着、还没写的那一次（排队那一刻的目标路径和阈值）：退出时同步写掉。写完、被下一次替换就清掉 ——
    /// 只写真排着的，不在退出时拿当前值去盖（S02：读不出来的 thresholds.json 不写回去；上次用的那份也不该被没动过的场次改掉）。
    private var pendingThresholdSave: (targets: [URL], state: ThresholdState)?

    /// willTerminate（见 init）：阈值防抖里还没写的写掉；VLM / 复审在跑就停掉 uv 和 python（先只给 uv 发 SIGTERM，等不到
    /// 再整组补刀，SubprocessGroup.reap）。返回子进程怎么收场的（没在跑 = nil，自检看）。最多阻塞两秒多一点。
    func prepareForQuit() -> SubprocessGroup.Outcome? {
        flushPendingThresholdSave()
        guard let child = processBox.terminateForQuit() else { return nil }
        let outcome = SubprocessGroup.reap(child: child.pid, group: child.group)
        SessionFiles.log.notice("退出时停掉 VLM 子进程 \(child.pid)：\(outcome.rawValue, privacy: .public)")
        return outcome
    }

    func flushPendingThresholdSave() {
        guard let pending = pendingThresholdSave else { return }
        pendingThresholdSave = nil
        thresholdSaveTask?.cancel()
        guard let data = try? JSONEncoder().encode(pending.state) else { return }
        for url in pending.targets { SessionFiles.writeLogged(data, to: url) }
    }

    /// 别的长任务（存储卡导入）共用顶栏的「取消」：换一面新旗子交出去。
    func freshCancelFlag() -> AnalysisEngine.CancelFlag {
        cancelFlag = AnalysisEngine.CancelFlag()
        return cancelFlag
    }

    // MARK: - Manual overrides

    private var overridesPath: URL { sessionDir.appendingPathComponent("overrides.json") }

    // MARK: 场次文件读坏了（审查 S02）

    /// 场次里的文件读坏了、已经挪开保住原件：批量页顶上一条橙色提醒，用户自己点掉才没（像 importNotice）。不放
    /// lastError：switchSession 读完这些文件以后会用「文件夹不存在」「预览已清理」改写它，分析也会清它。
    @Published var dataNotice: String?

    /// 场次里那几份整份重写的文件。
    enum PersistFile: CaseIterable {
        case overrides, clientPicks, clientNotes, bodyOffsets

        var label: String {
            switch self {
            case .overrides: return "判决"
            case .clientPicks: return "客户选中"
            case .clientNotes: return "客户备注"
            case .bodyOffsets: return "机身对时"
            }
        }
    }

    /// 原件在、却读不出来（或者解不开又挪不开）的：这一场不写它 —— 拿内存里的空的去盖，原件就没了。重新打开这一场再读。
    private var persistRefused: Set<PersistFile> = []
    /// 上面那几份里，这次打开以后又改过的（要写、被拒了）：改动只在内存里。常驻红条（persistError，点不掉），
    /// 切场次、移除当前这一场、退出前问一句（不硬拦：提示里的办法就是重新打开这一场，拦死了用户就困在这一场里）。
    /// 以前只有打开时那条橙色提醒，点掉以后接着改几百张，切走或退出时一声不响全丢。
    private var refusedDirty: Set<PersistFile> = []
    /// 这次打开这一场以后已经备份过（<名字>.bak）的文件。
    private var backedUpPaths: Set<String> = []

    /// 橙条最多显示几条提醒：一场里判决、AI 出处、客户选中、客户备注、对时、阈值一起坏，再加 sessions.json 那一条也放得下。
    static let dataNoticeCap = 6
    /// 橙条第一行「挤掉了几条」的开头（再加提醒时认出它、换成新的数）。
    private static let droppedNoticePrefix = "（另有 "
    /// 这次橙条（用户点掉以前）被挤掉的条数。
    private var droppedNotices = 0

    /// 加一条读坏文件的提醒（几场、几个文件各有问题时攒着，最多 dataNoticeCap 条）。以前超过 4 条直接丢掉最早的、
    /// 什么都不说；现在每条都记进日志，挤掉的在第一行说一共几条。
    func addDataNotice(_ text: String) {
        AppLog.notice("persist", "提醒：\(text)")
        if dataNotice == nil { droppedNotices = 0 }
        var lines = dataNotice.map { $0.components(separatedBy: "\n") } ?? []
        if lines.first?.hasPrefix(Self.droppedNoticePrefix) == true { lines.removeFirst() }
        lines.append(text)
        let overflow = lines.count - Self.dataNoticeCap
        if overflow > 0 {
            droppedNotices += overflow
            lines.removeFirst(overflow)
        }
        if droppedNotices > 0 {
            lines.insert(Self.droppedNoticePrefix + "\(droppedNotices) 条更早的提醒放不下，已记进日志：帮助 › 导出诊断信息…）", at: 0)
        }
        dataNotice = lines.joined(separator: "\n")
    }

    /// 提醒里说是哪一场。
    private var sessionLabel: String { photoDir.map { "「\($0.lastPathComponent)」" } ?? "" }

    /// 读坏文件那条提醒的尾巴：在哪个目录、为什么先别写 XMP。
    private var corruptNoticeTail: String {
        "。先别写 XMP：现在是自动判决，写进去会盖掉 LR 里的星级（文件在 \(sessionDir.path)）"
    }

    private func refusePersist(_ file: PersistFile, _ text: String) {
        persistRefused.insert(file)
        addDataNotice(text)
    }

    /// 打开这一场以后第一次改写某个文件之前复制一份 .bak（照 LabelStore 的 backedUpSinceLoad）。
    private func backupOnce(_ url: URL) {
        guard !backedUpPaths.contains(url.path) else { return }
        if SessionFiles.backup(url) { backedUpPaths.insert(url.path) }
    }

    // MARK: 判决、客户选中、对时没存上（审查 S01）

    /// 判决、客户选中、机身对时写盘失败（现实里只有盘满）：批量页顶上一条常驻红条 + 「重试」，同一个文件下一次写成功
    /// 才消失。以前全是 try? 吞掉，界面、日志都没有；切场次时 loadOverrides 从盘上读，内存里没存上的改判当场就没了。
    /// 不放 lastError：切场次、分析都会清它。
    @Published private(set) var persistError: String?
    /// 没写成的文件 → 原因（CardImporter.describe）。每次都整份重写，所以下一次改判本身就是重试；另外红条上的
    /// 「重试」、切场次之前、退出（willTerminate）时都再写一遍。
    private var persistFailures: [PersistFile: String] = [:]
    private var persistTerminateObserver: NSObjectProtocol?

    /// 写这一份，顺手把之前没写成的也再写一遍。
    private func persist(_ file: PersistFile) {
        for f in PersistFile.allCases where f == file || persistFailures[f] != nil {
            attemptWrite(f)
        }
        updatePersistError()
    }

    private func attemptWrite(_ file: PersistFile) {
        // 原件读不出来、挪不开的（S02）：不写，免得拿内存里的空的盖掉它；记下这一份有没存盘的改动（红条、离开前问）。
        // 不记进 persistFailures：重试永远写不成，「重试」和切场次前的拦截就再也过不去了。
        guard !writeRefused(file) else {
            refusedDirty.insert(file)
            return
        }
        do {
            // 场次目录被别的程序删了（访达里删、清理工具）：建回来再写，不然「文件不见了」永远重试不成、切不了场次。
            if !FileManager.default.fileExists(atPath: sessionDir.path) {
                try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            }
            switch file {
            case .overrides: try writeOverrides()
            case .clientPicks: try writeClientPicks()
            case .clientNotes: try writeClientNotes()
            case .bodyOffsets: try writeBodyOffsets()
            }
            persistFailures[file] = nil
        } catch {
            let why = CardImporter.describe(error)
            persistFailures[file] = why
            SessionFiles.log.error("写\(file.label, privacy: .public)失败：\(why, privacy: .public)")
        }
    }

    /// 红条上的「重试」、切场次之前、退出时：没写成的再写一遍。true = 都存上了（本来就没有挂着的也是 true）。
    /// 原件读不出来、这次打开以后又改过的（refusedDirty）重试也写不上，算没存上：退出时（QuitCoordinator.finish）照样问。
    @discardableResult
    func retryPersist() -> Bool {
        for f in PersistFile.allCases where persistFailures[f] != nil {
            attemptWrite(f)
        }
        updatePersistError()
        return persistFailures.isEmpty && refusedDirty.isEmpty
    }

    /// 红条上要不要「重试」：只有写失败（盘满）的才重试得上；原件读不出来、改动只在内存里的，重试没用。
    var persistRetryable: Bool { !persistFailures.isEmpty }

    /// 原件读不出来、这次打开以后又改过、改动只在内存里的那几份（实时桥切场次前要先问用户）。
    var refusedUnsaved: [PersistFile] { PersistFile.allCases.filter(refusedDirty.contains) }
    /// 拼图那边一样「原件读不出来、这次打开以后又改过」（AppModel 接 CollageStore.hasRefusedEdits；没接 = 没有）。
    var collageHasRefusedEdits: (() -> Bool)?
    /// 拼图工程写失败（盘满）、离开前再整份写一次也写不上：回原因（AppModel 接 CollageStore.projectUnsavedForLeaving；
    /// 没接 = 没有）。nil = 拼图盘上是最新的，或者是原件读坏了那一种（走 collageHasRefusedEdits 先问）。
    var collageUnsavedWrite: (() -> String?)?
    /// 离开这一场前要问的「只在内存里」的几样：批量页这几份，加上拼图。
    var refusedUnsavedLabels: [String] {
        var labels = refusedUnsaved.map(\.label)
        if collageHasRefusedEdits?() == true { labels.append("拼图") }
        return labels
    }

    /// 离开这一场之前，原件读不出来、只在内存里的改动要不要丢：(动作「切场次」, 说明) → true = 丢掉、照常离开。
    /// GUI 里弹框问（PersistLeaveAlert，无头不弹、直接放行）；自检换成假的；实时桥带了 confirm:true（AI 已经问过用户）时
    /// 临时换成放行。
    var confirmDiscardRefused: @MainActor (_ action: String, _ message: String) -> Bool = PersistLeaveAlert.ask

    /// 实时桥写工具的回复要说「存上没有」（审查 S01b）：这几份里现在还没存上的 —— 写失败（盘满，红条 persistError）、
    /// 原件读坏了这一场先不写（提醒在 dataNotice）。两样都空 = 盘上是最新的。
    func unsavedFiles(_ files: [PersistFile]) -> (failed: [PersistFile], refused: [PersistFile]) {
        (files.filter { persistFailures[$0] != nil }, files.filter(writeRefused))
    }

    /// 这一份这一场不写：原件读不出来、挪不开（persistRefused）。客户备注和客户选中是同一次导入、同一步撤销写的：选中不写时
    /// 备注也不写，不然盘上留下这次的备注、上次的选中，重新打开对不上。
    private func writeRefused(_ file: PersistFile) -> Bool {
        persistRefused.contains(file) || (file == .clientNotes && persistRefused.contains(.clientPicks))
    }

    /// 离开这一场（切场次、移除当前这一场）之前：还有没存上的就再写一次，还写不上就拦住 —— 不然 switchSession 的
    /// loadOverrides 从盘上读，内存里没存上的改判当场就没了。原件读不出来、只在内存里的改动不拦（重试写不上，
    /// 办法本来就是重新打开这一场），先问一句；用户点了「仍要…」才走，没点就留在这一场。
    private func persistBeforeLeaving(_ action: String) -> Bool {
        if !persistFailures.isEmpty {
            retryPersist()
            if !persistFailures.isEmpty {
                lastError = "这一场还有改动没存上：先腾出磁盘空间、点顶上红条的「重试」，存上以后再\(action)"
                return false
            }
        }
        // 拼图工程写失败（盘满）：批量页这几份没事、红条不出来，可切过去 attach 就换上新场次的工程，相册改动全丢 ——
        // 离开前再整份写一次，还写不上一样拦下（⌘Q 那一路是 projectUnsavedForQuit 问）。
        if let why = collageUnsavedWrite?() {
            lastError = "拼图没存上（\(why)）：先腾出磁盘空间，存上以后再\(action)（到时候会先整份再存一次）"
            return false
        }
        let labels = refusedUnsavedLabels
        guard !labels.isEmpty else { return true }
        let what = labels.joined(separator: "、")
        let message = "\(sessionLabel)的\(what)原件读不出来，为免覆盖没有写盘：这次打开以后的这些改动只在内存里，" +
                      "现在\(action)就没了（盘上的原件不受影响）。要留着改动，先别\(action)，修好或移走原件（在 \(sessionDir.path)）以后再说"
        guard confirmDiscardRefused(action, message) else {
            lastError = "没有\(action)：这一场的\(what)还有只在内存里的改动（原件读不出来，见顶上红条）"
            return false
        }
        SessionFiles.log.notice("\(action, privacy: .public)：用户确认丢掉只在内存里的\(what, privacy: .public)改动")
        refusedDirty = []
        updatePersistError()
        return true
    }

    private func updatePersistError() {
        let failed = PersistFile.allCases.filter { persistFailures[$0] != nil }
        let refused = refusedUnsaved
        guard !failed.isEmpty || !refused.isEmpty else {
            if persistError != nil { persistError = nil }
            return
        }
        var lines: [String] = []
        if !failed.isEmpty {
            let reasons = Set(failed.compactMap { persistFailures[$0] }).sorted().joined(separator: "、")
            let what = failed.map(\.label).joined(separator: "、")
            lines.append("\(sessionLabel)的\(what)没存上（\(reasons)）：改动还在，但只在内存里。" +
                         "腾出磁盘空间后点「重试」；存上之前切不了场次，也先别退出")
        }
        if !refused.isEmpty {
            let what = refused.map(\.label).joined(separator: "、")
            lines.append("\(sessionLabel)的\(what)原件读不出来，为免覆盖这一场不写盘：这次打开以后的改动只在内存里，" +
                         "切场次、退出就没了（会先问一句）。修好或移走原件（在 \(sessionDir.path)）后重新打开这一场，原件会读回来")
        }
        let text = lines.joined(separator: "\n")
        if persistError != text { persistError = text }
    }

    func setOverride(_ id: String, _ verdict: Verdict?) {
        setOverrideBatch([id], verdict)
    }

    /// ⌘Z 的一步：一次改判（每张原来的判决、原来是不是「接受推荐」钉的、原来是不是 AI 改的），或者一次导入 / 清除
    /// 客户选中（之前的整份）。两种放在同一条栈里：导入客户选择 → 改判 → ⌘Z ⌘Z 按时间倒着撤。
    private enum UndoStep {
        case verdicts([(id: String, previous: Verdict?, accepted: Bool, ai: AIOverride?)])
        case clientPicks(Set<String>)
        /// 一次导入带备注的客户回复 / 连备注一起清除：之前的整份客户选中和整份客户备注。
        case clientReply(picks: Set<String>, notes: [String: String])
        /// 按机身对时之前的整份偏移。
        case bodyOffsets([String: Int])
    }

    /// Undo stack for verdict overrides: one entry per user action, holding each
    /// touched id's PREVIOUS override (nil = was automatic). ⌘Z pops — a
    /// mis-keyed digit in tag-and-advance review mode costs one keystroke, not
    /// a hunt back through the filmstrip.
    @Published private var overrideUndoStack: [UndoStep] = []
    /// 真压进判决撤销栈的次数（改判、客户选中、对时都算）：只增不减，栈满丢掉最旧的也不回退。实时桥的 app_undo
    /// 拿它判断 AI 那一步之后用户又动过没有 —— 在 pushUndoStep 里数而不是 pushUndo(ids)：对时也压这条栈，
    /// 只数改判的话，用户对完时 AI 会把用户的对时当成自己那一步撤掉（§9.5.1 第二轮补）。
    private(set) var overrideUndoPushes = 0
    /// 判决撤销栈有几步（栈本身是私有的）。
    var overrideUndoDepth: Int { overrideUndoStack.count }

    var canUndoOverride: Bool { !overrideUndoStack.isEmpty }
    /// 上一步是对时（对时面板里的「撤销」只撤它，不去撤网格里的改判）。
    var canUndoBodyOffsets: Bool {
        if case .bodyOffsets = overrideUndoStack.last { return true }
        return false
    }

    /// 动手之前压一条撤销记录：每张原来的判决，和它原来是不是「接受推荐」钉的、是不是 AI 改的（⌘Z 连出处一起回去）。
    private func pushUndo(_ ids: some Collection<String>) {
        pushUndoStep(.verdicts(ids.map { ($0, overrides[$0], acceptedIDs.contains($0), aiOverrides[$0]) }))
    }

    private func pushUndoStep(_ step: UndoStep) {
        overrideUndoPushes += 1
        overrideUndoStack.append(step)
        if overrideUndoStack.count > 100 { overrideUndoStack.removeFirst() }
    }

    /// 返回这次撤销动到的照片 id —— 连拍挑选据此跳回出事的那一组。
    @discardableResult
    func undoLastOverride() -> [String] {
        guard let step = overrideUndoStack.popLast() else { return [] }
        guard case .verdicts(let last) = step else {
            if case .clientPicks(let previous) = step { return restoreClientPicks(previous) }
            if case .clientReply(let picks, let notes) = step { return restoreClientReply(picks: picks, notes: notes) }
            if case .bodyOffsets(let previous) = step { restoreBodyOffsets(previous) }
            return []
        }
        for (id, previous, accepted, ai) in last {
            if let previous {
                overrides[id] = previous
            } else {
                overrides.removeValue(forKey: id)
            }
            if accepted { acceptedIDs.insert(id) } else { acceptedIDs.remove(id) }
            aiOverrides[id] = ai
        }
        saveOverrides()  // 出处（aiOverrides）一起写
        applyOverrideChange(last.map(\.id))
        return last.map(\.id)
    }

    /// Batch form (⌘-click multi-select): one save + one recompute for the lot.
    func setOverrideBatch(_ ids: some Collection<String>, _ verdict: Verdict?) {
        pushUndo(ids)
        for id in ids {
            acceptedIDs.remove(id)
            if let verdict {
                overrides[id] = verdict
            } else {
                overrides.removeValue(forKey: id)
            }
        }
        dropAIMarks(ids)
        saveOverrides()
        applyOverrideChange(ids)
    }

    /// 实时桥（AI 的 cull_set_verdicts）改判：一组判决（nil = 恢复自动）一次写进去，一条撤销记录、一次保存、一次重算。
    /// 和 setOverrideBatch 一样算人工改判（判决钉住、✋），另外记下出处（aiOverrides → ai_overrides.json）；
    /// 恢复自动的那几张没有判决可记，出处一起拿掉。用户亲手改判走 setOverrideBatch，不走这里。
    func applyAIOverrides(_ changes: [(id: String, verdict: Verdict?)], opID: String, tool: String) {
        guard !changes.isEmpty else { return }
        pushUndo(changes.map(\.id))
        let now = Date()
        for (id, verdict) in changes {
            acceptedIDs.remove(id)
            guard let verdict else {
                overrides.removeValue(forKey: id)
                aiOverrides.removeValue(forKey: id)
                continue
            }
            // AI 改了好几次：previous 留 AI 第一次动它之前的（以后「撤销 AI 的全部改判」要回到那里）
            let first: String?
            if let mark = aiOverrides[id] { first = mark.previous } else { first = overrides[id]?.rawValue }
            overrides[id] = verdict
            aiOverrides[id] = AIOverride(opID: opID, tool: tool, at: now, previous: first, aiVerdict: verdict.rawValue)
        }
        saveOverrides()  // 出处（aiOverrides）一起写
        applyOverrideChange(changes.map(\.id))
    }

    /// 连拍组定案：`keepers` 留下，`candidates` 里其余的全部设为废片。
    ///
    /// 整组只压**一条**撤销记录——拆成两次 setOverrideBatch 的话 ⌘Z 要按两下才
    /// 能把组恢复原状，中间那一步还是个没人想要的半成品状态。
    ///
    /// 留下的那几张明确写成 override（默认精选），而不是"恢复自动"：用户挑中的
    /// 那张要是正好卡在闭眼/虚焦线下面，"恢复自动"会让它当场掉回废片里，
    /// 等于这次定案白点了。
    func keepOnly(_ keepers: some Collection<String>,
                  among candidates: some Collection<String>,
                  keeperVerdict: Verdict = .pick) {
        let all = Array(candidates)
        guard !all.isEmpty else { return }
        let keep = Set(keepers)
        pushUndo(all)
        for id in all {
            overrides[id] = keep.contains(id) ? keeperVerdict : .reject
            acceptedIDs.remove(id)
        }
        dropAIMarks(all)
        saveOverrides()
        applyOverrideChange(all)
    }

    /// 一组判决一次写进去：一条撤销记录、一次保存、一次重算。连拍挑选的 ⏎、分组行的
    /// 「接受推荐」/「只留这张」都走这里 —— 一组 8 张拆成 8 次 setOverride 的话，⌘Z 要按 8 下。
    /// `accepted`：分组行的「接受推荐」—— 原来是自动判的那几张记成「接受推荐」钉住的，不算人工改判
    /// （你亲手判过的照旧算你的）。
    func applyOverrides(_ changes: [String: Verdict], accepted: Bool = false) {
        guard !changes.isEmpty else { return }
        let ids = changes.keys.sorted()
        pushUndo(ids)
        for id in ids {
            if accepted, overrides[id] == nil || acceptedIDs.contains(id) {
                acceptedIDs.insert(id)
            } else {
                acceptedIDs.remove(id)
            }
            overrides[id] = changes[id]
        }
        dropAIMarks(ids)
        saveOverrides()
        applyOverrideChange(ids)
    }

    /// 一场的「推荐结果」：现在的精选留（自动提名的或你按 1 的），你手动标过可用的留作可用，
    /// 其余废。连拍挑选的初始草稿和分组行的「接受推荐」是同一个结果（「全部接受推荐」判决上也一样，
    /// 只是它不给本来就废的照片补写人工判决）。
    func recommendedDecision(for members: [BatchItem]) -> [String: Verdict] {
        var decision: [String: Verdict] = [:]
        for m in members {
            if m.verdict == .pick {
                decision[m.id] = .pick
            } else if m.verdict == .usable, overrides[m.id] == .usable {
                decision[m.id] = .usable
            } else {
                decision[m.id] = .reject
            }
        }
        return decision
    }

    /// 一场的全部成员，按拍摄顺序。走 Derived 里分好的 takeRows（二分找到这一场）：连拍挑选和
    /// 分组行每次重绘都要问，每次对全部照片 filter + sort 就是之前从网格里清掉的那个坑。
    func members(ofTake take: Int) -> [BatchItem] {
        let rows = takeRows
        var lo = 0, hi = rows.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if rows[mid].take < take { lo = mid + 1 } else { hi = mid }
        }
        if lo < rows.count, rows[lo].take == take,
           rows[lo].indices.allSatisfy({ $0 < items.count && items[$0].take == take }) {
            return rows[lo].indices.map { items[$0] }
        }
        // 下标和 items 对不上（换了 items 还没重算的那一帧）就老老实实扫一遍。
        return items.filter { $0.take == take }.sorted { a, b in
            let ta = a.captureTime ?? .distantPast, tb = b.captureTime ?? .distantPast
            return ta != tb ? ta < tb : a.id < b.id
        }
    }

    /// 有 2 张以上的「场」数 / 这些场里的照片总数 —— 回答"这场拍摄到底有多少
    /// 重复要取舍"。滑杆旁边实时显示，用户拧间隔时能立刻看到分堆变化。
    var takeStats: (takes: Int, photos: Int) {
        var t = 0, p = 0
        for (_, count) in takeSizes where count > 1 { t += 1; p += count }
        return (t, p)
    }

    /// 有 2 张以上成员的**近似重复**组数 / 照片数 —— 自动「只留最佳」作用的范围，
    /// 和上面的「场」不是一回事。
    var burstGroupStats: (groups: Int, photos: Int) {
        var g = 0, p = 0
        for (_, count) in groupSizes where count > 1 { g += 1; p += count }
        return (g, p)
    }

    /// overrides.json 的格式不动（老版本照样读得懂），「接受推荐」的来源另存一份。
    private var acceptedPath: URL { sessionDir.appendingPathComponent("accepted.json") }

    /// 读这一场的改判。以前读不出、解不开都直接 return（和「没有这个文件」一条路），之后随便改一张，saveOverrides
    /// 就拿内存里那几条把原文件整份盖掉，accepted.json 也被 isEmpty 那支删掉（审查 S02）。
    private func loadOverrides() {
        persistRefused.remove(.overrides)
        refusedDirty.remove(.overrides)
        backedUpPaths.subtract([overridesPath.path, acceptedPath.path, aiOverridesPath.path])
        let stamp = SessionFiles.timestamp()
        switch SessionFiles.read([String: String].self, at: overridesPath, stamp: stamp) {
        case .missing:
            return
        case .ok(let raw):
            overrides = raw.compactMapValues(Verdict.init(rawValue:))
        case .corrupt(let moved?):
            // accepted.json 只对得上原来那份判决：一起挪开（同一个时间，好配对），别让下一次保存把它删掉。
            var aside = ""
            if FileManager.default.fileExists(atPath: acceptedPath.path) {
                guard let acceptedMoved = SessionFiles.moveAside(acceptedPath, stamp: stamp) else {
                    refusePersist(.overrides, "\(sessionLabel)的人工改判文件 overrides.json 解不开，原件已挪成 \(moved.lastPathComponent)；" +
                                  "accepted.json 挪不开，为免覆盖，这一场的改判先不存盘" + corruptNoticeTail)
                    return
                }
                aside = "（accepted.json 一起挪成 \(acceptedMoved.lastPathComponent)）"
            }
            // ai_overrides.json 是这份判决的出处（哪几张是 AI 改的）：一样一起挪开。留在原处的话，下一次 AI 改判、改一张再 ⌘Z
            // 就拿内存里空的 / 新的几条把它整份盖掉、删掉，原件修好放回去以后 AI 改过哪些也找不回来了。
            if FileManager.default.fileExists(atPath: aiOverridesPath.path) {
                guard let aiMoved = SessionFiles.moveAside(aiOverridesPath, stamp: stamp) else {
                    refusePersist(.overrides, "\(sessionLabel)的人工改判文件 overrides.json 解不开，原件已挪成 \(moved.lastPathComponent)\(aside)；" +
                                  "ai_overrides.json 挪不开，为免覆盖，这一场的改判先不存盘" + corruptNoticeTail)
                    return
                }
                aside += "（ai_overrides.json 一起挪成 \(aiMoved.lastPathComponent)）"
            }
            addDataNotice("\(sessionLabel)的人工改判文件 overrides.json 解不开（被手改过或写坏了），原件已挪成 " +
                          "\(moved.lastPathComponent)\(aside)，这一场的判决先按自动的显示" + corruptNoticeTail)
            return
        case .corrupt(nil):
            refusePersist(.overrides, "\(sessionLabel)的人工改判文件 overrides.json 解不开、也挪不开，为免覆盖，这一场的改判先不存盘" +
                          "（修好或移走这个文件后重新打开这一场）" + corruptNoticeTail)
            return
        case .unreadable(let why):
            refusePersist(.overrides, "\(sessionLabel)的人工改判文件 overrides.json 读不出来（\(why)），为免覆盖，这一场的改判先不存盘" +
                          "（重新打开这一场再读一次）" + corruptNoticeTail)
            return
        }
        switch SessionFiles.read([String].self, at: acceptedPath, stamp: stamp) {
        case .missing:
            break
        case .ok(let accepted):
            acceptedIDs = Set(accepted).filter { overrides[$0] != nil }
        case .corrupt(let moved?):
            addDataNotice("\(sessionLabel)的 accepted.json 解不开，原件已挪成 \(moved.lastPathComponent)：" +
                          "「接受推荐」钉住的那几张这回算成人工改判（判决本身没变）")
        case .corrupt(nil), .unreadable:
            refusePersist(.overrides, "\(sessionLabel)的 accepted.json 读不出来、也挪不开，为免覆盖，这一场的改判先不存盘" +
                          "（修好或移走这个文件后重新打开这一场）")
        }
    }

    private func saveOverrides() { persist(.overrides) }

    private func writeOverrides() throws {
        let data = try JSONEncoder().encode(overrides.mapValues(\.rawValue))
        backupOnce(overridesPath)
        // .atomic: a crash mid-write here used to cost every manual verdict
        // of the shoot.
        try data.write(to: overridesPath, options: .atomic)
        try writeAIOverrides()
        if acceptedIDs.isEmpty {
            guard FileManager.default.fileExists(atPath: acceptedPath.path) else { return }
            backupOnce(acceptedPath)
            try SessionFiles.remove(acceptedPath)
        } else {
            let accepted = try JSONEncoder().encode(acceptedIDs.sorted())
            backupOnce(acceptedPath)
            try accepted.write(to: acceptedPath, options: .atomic)
        }
    }

    /// AI 改判的出处也另存一份（和 accepted.json 一样挨着 overrides.json，overrides.json 的格式不动）：
    /// {id: {op_id, tool, at, previous, ai_verdict}}，老版本 app 不认它也不碍事。
    private var aiOverridesPath: URL { sessionDir.appendingPathComponent("ai_overrides.json") }

    /// 在 loadOverrides 之后调。只留现在判决还等于 AI 判的、也不是「接受推荐」钉的：老版本 app 打开过这一场、改了判决又
    /// 不维护这份文件，对不上的就丢掉（比 accepted.json 只看「在不在」严）。
    /// 和 overrides.json 一样走 SessionFiles（审查 S02 跟进）：以前读不出、解不开都当空，下一次 AI 改判就拿新的几条整份盖掉。
    /// 解不开挪开、提示；读不出来 / 挪不开就整份判决这一场不写（它和 overrides.json 一起写，见 writeOverrides）。
    private func loadAIOverrides() {
        aiOverrides = [:]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        switch SessionFiles.read([String: AIOverride].self, at: aiOverridesPath, decoder: decoder) {
        case .missing:
            break
        case .ok(let raw):
            aiOverrides = raw.filter { id, mark in overrides[id]?.rawValue == mark.aiVerdict && !acceptedIDs.contains(id) }
        case .corrupt(let moved?):
            addDataNotice("\(sessionLabel)的 AI 改判出处 ai_overrides.json 解不开（被手改过或写坏了），原件已挪成 " +
                          "\(moved.lastPathComponent)：AI 改过的那几张这回算成人工改判（判决本身没变）")
        case .corrupt(nil):
            refusePersist(.overrides, "\(sessionLabel)的 AI 改判出处 ai_overrides.json 解不开、也挪不开，为免覆盖，这一场的改判先不存盘" +
                          "（修好或移走这个文件后重新打开这一场）")
        case .unreadable(let why):
            refusePersist(.overrides, "\(sessionLabel)的 AI 改判出处 ai_overrides.json 读不出来（\(why)），为免覆盖，这一场的改判先不存盘" +
                          "（重新打开这一场再读一次）")
        }
    }

    /// AI 改判的出处和判决一起写（writeOverrides）：一样跟着 persistRefused（原件读不出来时不写不删）、写失败进红条、能重试、
    /// 打开以后第一次改写前留 .bak。以前单独 try? 写，失败了谁都不知道，判决不存盘的那一场它照样被盖掉、删掉。
    private func saveAIOverrides() { persist(.overrides) }

    private func writeAIOverrides() throws {
        guard !aiOverrides.isEmpty else {
            guard FileManager.default.fileExists(atPath: aiOverridesPath.path) else { return }
            backupOnce(aiOverridesPath)
            try SessionFiles.remove(aiOverridesPath)
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(aiOverrides)
        backupOnce(aiOverridesPath)
        try data.write(to: aiOverridesPath, options: .atomic)
    }

    /// 你亲手动过的这几张不再算 AI 改的（改判、定案、接受推荐、移进废纸篓都走这里）。只改内存：调用方接着 saveOverrides，
    /// 出处和判决一起写。
    private func dropAIMarks(_ ids: some Collection<String>) {
        for id in ids { aiOverrides.removeValue(forKey: id) }
    }

    // MARK: - 客户选中（client_picks.json）

    private var clientPicksPath: URL { sessionDir.appendingPathComponent("client_picks.json") }

    private func loadClientPicks() {
        persistRefused.remove(.clientPicks)
        refusedDirty.remove(.clientPicks)
        backedUpPaths.remove(clientPicksPath.path)
        var loaded: [String] = []
        defer { clientPicks = Set(loaded) }
        switch SessionFiles.read([String].self, at: clientPicksPath) {
        case .missing:
            break
        case .ok(let ids):
            loaded = ids
        case .corrupt(let moved?):
            addDataNotice("\(sessionLabel)的客户选中 client_picks.json 解不开（被手改过或写坏了），原件已挪成 " +
                          "\(moved.lastPathComponent)，这一场先当没有客户选中" + corruptNoticeTail)
        case .corrupt(nil):
            refusePersist(.clientPicks, "\(sessionLabel)的客户选中 client_picks.json 解不开、也挪不开，为免覆盖，这一场的客户选中先不存盘" +
                          "（修好或移走这个文件后重新打开这一场）")
        case .unreadable(let why):
            refusePersist(.clientPicks, "\(sessionLabel)的客户选中 client_picks.json 读不出来（\(why)），为免覆盖，这一场的客户选中先不存盘" +
                          "（重新打开这一场再读一次）")
        }
    }

    private func saveClientPicks() { persist(.clientPicks) }

    private func writeClientPicks() throws {
        backupOnce(clientPicksPath)
        if clientPicks.isEmpty {
            try SessionFiles.remove(clientPicksPath)
        } else {
            try JSONEncoder().encode(clientPicks.sorted()).write(to: clientPicksPath, options: .atomic)
        }
    }

    /// 换成这一份客户选中（导入 = 加上去，清除 = 空集）：一条撤销记录、一次保存，再重算一遍
    /// （客户选中数、「XMP 过期」都在 Derived 里；判决不受影响）。和原来一样就什么都不做。
    func setClientPicks(_ picks: Set<String>) {
        guard picks != clientPicks else { return }
        pushUndoStep(.clientPicks(clientPicks))
        clientPicks = picks
        saveClientPicks()
        applyThresholds()
    }

    /// ⌘Z 撤回一次导入 / 清除。返回这次变了的照片（按网格顺序）。
    private func restoreClientPicks(_ previous: Set<String>) -> [String] {
        let touched = clientPicks.symmetricDifference(previous)
        clientPicks = previous
        saveClientPicks()
        applyThresholds()
        return items.map(\.id).filter(touched.contains)
    }

    // MARK: - 客户备注（client_notes.json）

    private var clientNotesPath: URL { sessionDir.appendingPathComponent("client_notes.json") }

    /// 和客户选中一样走 SessionFiles（审查 S02 跟进）：以前解不开就静默当空，下一次导入带备注的回复就拿这次的几条整份盖掉
    /// 上一轮客户的修图要求；写失败只设一下 lastError（切场次就清掉），重试、切场次前的拦截都不管它。
    private func loadClientNotes() {
        persistRefused.remove(.clientNotes)
        refusedDirty.remove(.clientNotes)
        backedUpPaths.remove(clientNotesPath.path)
        var loaded: [String: String] = [:]
        defer { clientNotes = loaded }
        switch SessionFiles.read([String: String].self, at: clientNotesPath) {
        case .missing:
            break
        case .ok(let notes):
            loaded = notes
        case .corrupt(let moved?):
            addDataNotice("\(sessionLabel)的客户备注 client_notes.json 解不开（被手改过或写坏了），原件已挪成 " +
                          "\(moved.lastPathComponent)，这一场先当没有客户备注（客户的修图要求还在那个文件里）")
        case .corrupt(nil):
            refusePersist(.clientNotes, "\(sessionLabel)的客户备注 client_notes.json 解不开、也挪不开，为免覆盖，这一场的客户备注先不存盘" +
                          "（修好或移走这个文件后重新打开这一场）")
        case .unreadable(let why):
            refusePersist(.clientNotes, "\(sessionLabel)的客户备注 client_notes.json 读不出来（\(why)），为免覆盖，这一场的客户备注先不存盘" +
                          "（重新打开这一场再读一次）")
        }
    }

    private func saveClientNotes() { persist(.clientNotes) }

    private func writeClientNotes() throws {
        backupOnce(clientNotesPath)
        if clientNotes.isEmpty {
            try SessionFiles.remove(clientNotesPath)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(clientNotes).write(to: clientNotesPath, options: .atomic)
    }

    /// 客户选中和客户备注一起换（导入带备注的回复；清除客户选中时备注一起清）：一条撤销记录，⌘Z 两样一起回去。
    func setClientReply(picks: Set<String>, notes: [String: String]) {
        guard picks != clientPicks || notes != clientNotes else { return }
        pushUndoStep(.clientReply(picks: clientPicks, notes: clientNotes))
        clientPicks = picks
        clientNotes = notes
        saveClientPicks()
        saveClientNotes()
        applyThresholds()
    }

    /// ⌘Z 撤回一次带备注的导入 / 清除：选中变了的、备注变了的都算动到（按网格顺序）。
    private func restoreClientReply(picks: Set<String>, notes: [String: String]) -> [String] {
        let renoted = Set(clientNotes.keys).union(notes.keys).filter { clientNotes[$0] != notes[$0] }
        clientNotes = notes
        saveClientNotes()
        let touched = Set(restoreClientPicks(picks)).union(renoted)
        return items.map(\.id).filter(touched.contains)
    }

    /// Canonical display order for reject-reason chips and slider kill-counts.
    static let reasonOrder = ["文件损坏", "连拍重复", "闭眼", "虚焦", "曝光裁切", "欠曝", "过曝", "人脸质量低", "VLM建议淘汰"]

    /// 淘汰理由在界面上怎么写（优化分析 NU10）：理由本身照旧是 "VLM建议淘汰"（rejectReasons、理由筛选、--verdicts、
    /// 判决回归的期望文件、MCP 的 reasons 都按这串字认），只是界面上不露「VLM」，写成「本地模型建议淘汰」。
    nonisolated static func reasonLabel(_ reason: String) -> String {
        reason == "VLM建议淘汰" ? "本地模型建议淘汰" : reason
    }

    /// Within ±15% of any ACTIVE threshold — the photos a small slider nudge
    /// would flip either way.
    func isBorderline(_ item: BatchItem) -> Bool {
        Self.isBorderline(item, focus: focusThreshold, exposure: exposureThreshold, faceQuality: faceQualityThreshold)
    }

    /// 同上，三条线由调用的人给：整场重算时每张都问，每问一次读四遍 @Published（拖一格阈值滑杆 7980 张时占重算的
    /// 两成多，优化分析 2026-11-18 PI-04）。
    static func isBorderline(_ item: BatchItem, focus: Double, exposure clip: Double, faceQuality: Double) -> Bool {
        isBorderline(LineInput(item), lines: Lines(focus: focus, exposure: clip, faceQuality: faceQuality))
    }

    /// 同上，照片只给线要看的那几个数（拖阈值滑杆的快路径整场数临界时按下标就地读，不整张拷）。
    static func isBorderline(_ input: LineInput, lines: Lines) -> Bool {
        if lines.focus > 0, abs(input.focus - lines.focus) <= lines.focus * 0.15 { return true }
        if abs(input.clip - lines.exposure) <= lines.exposure * 0.15 { return true }
        if lines.faceQuality > 0, let quality = input.faceQuality {
            let threshold = Self.compensatedQualityThreshold(
                slider: lines.faceQuality, faceAreaPct: input.faceAreaPct)
            if abs(quality - threshold) <= threshold * 0.15 { return true }
        }
        return false
    }

    // MARK: - Pipeline invocation

    /// Streaming buffer: analysis results accumulate here (main actor) and are
    /// flushed into `items` in small batches, so the grid fills as the engine
    /// works instead of appearing all at once after minutes on a big shoot.
    private var provisionalBuffer: [BatchItem] = []
    private var provisionalCount = 0

    private func appendProvisional(_ analysis: AnalysisEngine.PhotoAnalysis) {
        guard isRunning else { return }  // late arrivals after cancel/error
        provisionalCount += 1
        provisionalBuffer.append(Self.provisionalItem(from: analysis, group: -provisionalCount))
        // Batched: per-photo @Published mutation would make SwiftUI diff the
        // whole grid ~25×/s. Every 20 photos keeps it visibly "live" and cheap.
        if provisionalBuffer.count >= 20 { flushProvisional() }
    }

    private func flushProvisional() {
        guard !provisionalBuffer.isEmpty else { return }
        // Re-analyzed photos replace their stale rows in place; new ones append.
        let incoming = Set(provisionalBuffer.map(\.id))
        var updated = items
        // Keep a re-analyzed photo's slot in the folder order; brand-new ones
        // go after the last known position so the grid doesn't shuffle mid-run.
        let oldOrder = Dictionary(updated.map { ($0.id, $0.order) }, uniquingKeysWith: { a, _ in a })
        var nextOrder = (updated.map(\.order).max() ?? -1) + 1
        updated.removeAll { incoming.contains($0.id) }
        for var fresh in provisionalBuffer {
            if let known = oldOrder[fresh.id] {
                fresh.order = known
            } else {
                fresh.order = nextOrder
                nextOrder += 1
            }
            updated.append(fresh)
        }
        Self.applyBodyClock(&updated, offsets: bodyOffsets)
        Self.assignTakes(&updated, gapSec: takeGapSec)
        Self.sort(&updated, by: sortOrder)
        items = updated
        provisionalBuffer.removeAll()
        rebuildGroupSizes()
        applyThresholds()
    }

    /// BatchItem from an in-flight engine result. Burst group is a unique
    /// NEGATIVE placeholder (no siblings yet → no false group dynamics); the
    /// real groups arrive with loadResults() when the run finishes.
    private static func provisionalItem(from a: AnalysisEngine.PhotoAnalysis, group: Int) -> BatchItem {
        BatchItem(
            id: a.id,
            previewPath: a.previewRelPath,
            rawPath: a.rawPath,
            decodePath: a.decodePath,
            sharpness: a.sharpness,
            worstClipPct: max(a.subjectHighlightClipPct, a.subjectShadowClipPct),
            eyeClosed: a.eyeClosed,
            faceQuality: a.faceQuality,
            faceCount: a.subjectFaceCount,
            faceBbox: a.faceBbox,
            faceAreaPct: a.faceAreaPct,
            faces: a.subjectFaces.map {
                FaceInfo(bbox: $0.bbox, eyeClosed: $0.eyeClosed, ear: $0.ear, areaPct: $0.areaPct)
            },
            burstGroup: group,
            expressionScore: nil,
            vlmReject: false,
            vlmCompositionIssues: [],
            vlmReason: nil,
            appealClosedEyes: nil,
            appealSubjectSharp: nil,
            appealIntentionalExposure: nil,
            appealReason: nil,
            captureTime: a.captureTime,
            exif: ExifMeta(shutterSec: a.shutterSec, aperture: a.aperture, iso: a.iso,
                           focal35: a.focal35, lens: a.lensModel),
            horizonDeg: a.horizonDeg,
            camera: a.cameraModel,
            bodySerial: a.bodySerial,
            fileCorrupt: a.fileCorrupt,
            brokenPairPath: a.brokenPairPath,
            faceLuma: a.faceLuma,
            frameLuma: a.frameLuma,
            frameLumaP99: a.frameLumaP99,
            captureSubsec: a.captureSubsec,
            sharpnessScope: a.sharpnessScope,
            focus: a.focusRatio * focusScale
        )
    }

    func runAnalysis() {
        guard let dir = photoDir else { return }
        guard !isRunning else { return }
        isRunning = true
        analyzing = true
        lastError = nil
        cancelFlag = AnalysisEngine.CancelFlag()
        let flag = cancelFlag
        let data = sessionDir
        // Old items STAY on screen: with incremental reuse most of them are
        // still valid, and re-analyzed photos stream in as in-place
        // replacements (flushProvisional swaps by id).
        provisionalBuffer = []
        provisionalCount = 0
        // 分析之后换过原图的（开跑前比：分析会把 layer1 的指纹更新掉）。
        let replacedSources = SourceRefresh.stale(items.map {
            SourceRefresh.Photo(id: $0.id, source: $0.decodePath, preview: $0.previewPath)
        }, sessionDir: sessionDir)
        // 分析前网格里每张的预览 / 原图路径：收尾时只清这里面重写了预览的（stalePreviewPaths）。
        let cachedPaths = Dictionary(items.map { ($0.id, [$0.previewPath, $0.decodePath]) },
                                     uniquingKeysWith: { first, _ in first })
        let sleepGuard = longTasks.begin(.analysis)
        // 「上次分析没跑完」的标记（QuitSafety.swift）：跑完、取消、出错都在 isRunning 落下之前删掉；崩溃、强退删不到。
        UnfinishedAnalysis.begin(in: data)
        // 引擎在并发线程上回调（@Sendable）：回到主线程要做的两件事在这里先做好、各自 [weak self]，跳回主线程的那一下只捕获它们。
        // 以前写在下面 Task.detached { [weak self] in … } 里，内层的 [weak self] 读的是外层那个 weak var（Swift 6 语言模式下是错误）。
        let showPhoto: @MainActor @Sendable (AnalysisEngine.PhotoAnalysis) -> Void = { [weak self] analysis in
            self?.appendProvisional(analysis)
        }
        let showProgress: @MainActor @Sendable (String, Double?) -> Void = { [weak self] message, fraction in
            self?.progressText = message
            self?.progressFraction = fraction
        }
        let dropReplaced: @MainActor @Sendable (Set<String>, URL?) -> Void = { [weak self] ids, backup in
            self?.dropReplacedRecords(ids, backup: backup)
        }

        Task.detached { [weak self] in
            defer { sleepGuard.end() }  // 所有出口都放掉防睡眠（审查 S05c）
            // Runs natively (ImageIO/Vision) — no Python, no external deps.
            // Artifacts keep the prepare.py/layer1.py format so the VLM stage
            // (layer2.py) stays unchanged.
            await MainActor.run { [weak self] in self?.progressText = "分析中..." }
            let summary: AnalysisEngine.Summary
            do {
                summary = try AnalysisEngine.analyzeFolder(
                    dir, dataDir: data, cancel: flag,
                    onReplaced: { ids, backup in
                        // 等内存里的也拿掉了再往下分析：这中间你改一张判决，存盘会把刚拿掉的旧记录又写回去。
                        DispatchQueue.main.sync { MainActor.assumeIsolated { dropReplaced(ids, backup) } }
                    },
                    onPhoto: { analysis in
                        Task { @MainActor in showPhoto(analysis) }
                    }
                ) { message in
                    let fraction = Self.parseFraction(message)
                    Task { @MainActor in showProgress(message, fraction) }
                }
            } catch {
                UnfinishedAnalysis.end(in: data)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.lastError = "分析失败: \(error.localizedDescription)"
                    self.isRunning = false
                    self.analyzing = false
                    self.provisionalBuffer = []
                    self.loadResults()      // restore whatever the disk still has
                    self.applyThresholds()
                }
                return
            }
            UnfinishedAnalysis.end(in: data)  // 跑完或取消（引擎已经把做完的写好了）

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.progressFraction = nil
                self.provisionalBuffer = []
                // 改了名认回原来 id 的（EC-02）：XMP 写在原片旁边，改名以后新名字旁边没有（访达改名不带 .xmp），
                // 记下的「写过」不作数了 —— 拿掉，进「XMP 待更新」，点一下写到新名字旁边。取消了也照样认回、照样拿掉。
                if !summary.refound.isEmpty { self.dropXMPMarks(Set(summary.refound)) }
                self.loadResults()          // authoritative results (real burst groups)
                self.applyThresholds()
                if summary.cancelled {
                    // The engine now writes what it finished, so the partial set
                    // is on disk and reusable by the next run.
                    self.progressText = "已取消: 已保存 \(summary.analyzed + summary.reused) 张结果，下次分析直接复用"
                } else {
                    self.progressText = summary.reused > 0
                        ? "完成: 分析 \(summary.analyzed) 张 · 复用 \(summary.reused) 张未变"
                        : "完成: \(summary.analyzed) 张"
                    if !summary.refound.isEmpty {
                        self.progressText += " · 认回 \(summary.refound.count) 张改了名的（改判、客户选中都还在）"
                    }
                    if let note = Self.analysisProblemNote(failed: summary.failed, corrupt: summary.corrupt,
                                                           brokenPair: summary.brokenPair,
                                                           skippedFolders: summary.skippedFolders) {
                        self.lastError = note
                    }
                }
                self.isRunning = false
                self.analyzing = false
                if !self.items.isEmpty { self.touchSessionIndex() }
                // 以前无条件 previewsChanged: true，网格收到就把四个图片缓存整份清掉、看得见的格子全部重解：
                // 「重新分析」一张没重做、或者只新拷进 20 张也一样。现在只清真重写了预览的旧照片。
                let stale = Self.stalePreviewPaths(before: cachedPaths, written: summary.previewsWritten)
                // 原图换过、这次重新分析了的：记下现在的尺寸（拼图里记着的尺寸跟着换，SourceRefresh）。
                let redone = Set(summary.previewsWritten)
                SourceRefresh.record(replacedSources.filter { redone.contains($0.id) }, sessionDir: self.sessionDir)
                // 在这里作废，不靠批量页的视图收通知：用户点了「重新分析」就去拼图页干别的时，批量页不在视图树里、收不到，
                // 回来网格还是旧图（数值新、图旧）。键带代数，回到网格时那几格的 .task(id:) 换键、自己重解。
                ThumbCache.invalidate(paths: stale)
                self.postResultsChanged(previewsChanged: !stale.isEmpty, stalePaths: stale)
            }
        }
    }

    /// 分析跑完、有解不开 / 文件损坏的照片时状态栏那句（没有 = nil）。名单和别处的失败名单同一个写法：前 3 张、多了写
    /// 「等 N 张」（FailureNames.list，EC-08；以前这里前 5 张加「...」）。解不开的就是状态栏「N 张没进网格」数的那种（EC-01），
    /// 这里用同一个说法。坏文件照样在网格里（看得到缺的那截），判废片；要紧的是别把卡格式化了。
    nonisolated static func analysisProblemNote(failed: [String], corrupt: [String], brokenPair: [String] = [],
                                                skippedFolders: [ImageLoader.SkippedFolder] = []) -> String? {
        // 拆开拼：一长串插值 + 三元在 CI 的 Xcode 16 上类型检查会慢。
        var problems: [String] = []
        if !failed.isEmpty {
            let list = FailureNames.list(failed, unit: "张")
            problems.append("\(failed.count) 张解不开、没进网格 (文件损坏、格式不支持或仍在拷贝中): " + list)
        }
        if !corrupt.isEmpty {
            let list = FailureNames.list(corrupt, unit: "张")
            problems.append("\(corrupt.count) 张文件损坏 (不完整，可能读卡出错或拷贝中断)，已判废片: " + list
                            + " —— 卡先别格式化，从卡上重新拷一次")
        }
        if !brokenPair.isEmpty {
            let list = FailureNames.list(brokenPair, unit: "张")
            problems.append("\(brokenPair.count) 张的 JPG 坏了 (不完整、是空的或打不开)，RAW 可用：按 RAW 的画面判的，没因此判废片: "
                            + list + " —— 卡先别格式化，从卡上重新拷一次")
        }
        if let note = ImageLoader.SkippedFolder.note(skippedFolders) { problems.append(note) }
        return problems.isEmpty ? nil : problems.joined(separator: "；")
    }

    /// 重新分析认出「同一个路径换了别的照片」以后（盘上的旧记录引擎已经备份、拿掉了）：内存里的也拿掉，不然下一次存盘又写回去、
    /// 套到新照片上。撤销记录一起清（⌘Z 会把旧改判撤回来）。
    private func dropReplacedRecords(_ ids: Set<String>, backup: URL?) {
        for id in ids {
            overrides.removeValue(forKey: id)
            acceptedIDs.remove(id)
            aiOverrides.removeValue(forKey: id)
            clientNotes.removeValue(forKey: id)
            xmpState?.marks[id] = nil
            xmpState?.foreign.remove(id)
        }
        clientPicks.subtract(ids)
        if let shared = xmpState?.sharedSidecar { xmpState?.sharedSidecar = shared.filter { !ids.contains($0) } }
        overrideUndoStack = []
        items.removeAll { ids.contains($0.id) }
        rebuildGroupSizes()
        applyThresholds()
        // 本来就什么都没记着的（没改过判、客户没选过）不用打扰。
        guard let backup else { return }
        addDataNotice("\(sessionLabel)里有 \(ids.count) 张是换过的新照片（同一个文件名，拍摄时间和大小都和上次分析的不一样，" +
                      "\(FailureNames.list(ids.sorted(), unit: "张"))）：旧的改判、客户选中、备注没有套到它们上面。" +
                      "旧记录另存在 \(backup.path)")
    }

    /// VLM judges only the photos that survive the CURRENT thresholds + manual
    /// overrides — no tokens wasted on photos already rejected. Run it after
    /// tuning the sliders; results merge in and refine picks/rejects.
    func runVLMOnSurvivors() {
        guard !isRunning, !items.isEmpty else { return }
        isRunning = true
        lastError = nil
        processBox.resetCancellation()
        let data = sessionDir
        let root = pythonRoot
        let box = processBox
        let survivors = items.filter { $0.verdict != .reject }.map(\.id)
        let count = survivors.count
        let summaryBox = SummaryBox()
        let backendArgs = ["--backend", "ollama",
                           "--base-url", "http://localhost:11434",
                           "--model", Self.ollamaModel]
        let sleepGuard = longTasks.begin(.vlm)

        Task.detached { [weak self] in
            defer { sleepGuard.end() }  // 所有出口（含探 Ollama 失败、写清单失败）都放掉防睡眠（审查 S05c）
            guard let self else { return }
            // Preflight: fail in 2s with an actionable message instead of letting
            // the Python subprocess time out against a server that isn't there.
            guard await self.checkVLMServer() else {
                await MainActor.run { [weak self] in
                    self?.lastError = "Ollama 服务未运行 — 先点“启动服务” (模型: ollama pull \(Self.ollamaModel))"
                    self?.isRunning = false
                }
                return
            }
            await MainActor.run { [weak self] in self?.progressText = "本地模型精审 \(count) 张幸存照片 (每张约6秒)..." }
            let idsFile = data.appendingPathComponent("vlm_ids.txt")
            do {
                try survivors.joined(separator: "\n").write(to: idsFile, atomically: true, encoding: .utf8)
            } catch {
                await MainActor.run { [weak self] in
                    self?.lastError = "写入待分析清单失败: \(error.localizedDescription)"
                    self?.isRunning = false
                }
                return
            }
            let result = Self.runProcess(
                executable: Self.uvExecutable,
                arguments: ["run", "python", "layer2.py"]
                    + backendArgs
                    + ["--manifest", data.appendingPathComponent("manifest.json").path,
                       "--layer1", data.appendingPathComponent("layer1_results.json").path,
                       "--out", data.appendingPathComponent("layer2_results.json").path,
                       "--no-layer1-filter",
                       "--ids-file", idsFile.path,
                       "--progress",
                       "--concurrency", "2"],
                cwd: root,
                box: box,
                onStdoutLine: { line in
                    if let s = Self.parseSummary(line) { summaryBox.set(s); return }
                    guard line.hasPrefix("PROGRESS ") else { return }
                    let parts = line.dropFirst("PROGRESS ".count).split(separator: "/")
                    guard parts.count == 2, let done = Int(parts[0]), let total = Int(parts[1]), total > 0 else { return }
                    Task { @MainActor [weak self] in
                        self?.progressText = "精审中 \(done)/\(total)..."
                        self?.progressFraction = Double(done) / Double(total)
                    }
                }
            )
            let summary = summaryBox.value
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.progressFraction = nil
                switch result {
                case .success:
                    self.loadResults()
                    self.applyThresholds()
                    self.progressText = "精审完成"
                    self.warnOnPartialVLMFailure(summary, label: "精审")
                    self.postResultsChanged(previewsChanged: false)
                case .failure(let message):
                    self.lastError = "精审失败 (服务在跑吗? 先点“启动服务”): \(message)"
                case .cancelled:
                    self.loadResults()   // 已判完的那部分留下来
                    self.applyThresholds()
                    self.progressText = "精审已取消 (已完成的判决已保留)"
                }
                self.isRunning = false
            }
        }
    }

    /// layer2.py's closing `SUMMARY ok=<n> err=<n> total=<n>` line. The exit
    /// code alone only says "at least one photo worked": 199 of 200 failing
    /// after Ollama fell over mid-run used to show as a clean "VLM 完成".
    struct VLMSummary: Sendable { let ok: Int; let err: Int; let total: Int }

    final class SummaryBox: @unchecked Sendable {
        private var stored: VLMSummary?
        private let lock = NSLock()
        func set(_ s: VLMSummary) { lock.lock(); stored = s; lock.unlock() }
        var value: VLMSummary? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    nonisolated static func parseSummary(_ line: String) -> VLMSummary? {
        guard line.hasPrefix("SUMMARY ") else { return nil }
        var fields: [String: Int] = [:]
        for token in line.dropFirst("SUMMARY ".count).split(separator: " ") {
            let kv = token.split(separator: "=", maxSplits: 1)
            if kv.count == 2, let n = Int(kv[1]) { fields[String(kv[0])] = n }
        }
        guard let ok = fields["ok"], let err = fields["err"], let total = fields["total"] else { return nil }
        return VLMSummary(ok: ok, err: err, total: total)
    }

    private func warnOnPartialVLMFailure(_ summary: VLMSummary?, label: String) {
        guard let summary, summary.err > 0 else { return }
        lastError = "\(label): \(summary.ok) 张成功, \(summary.err) 张失败 (服务中途出错或超时?)。失败的照片保持原判决，可再点一次续跑"
    }

    /// Appeal court: re-examine AUTO-rejected photos (manual rejects are the
    /// photographer's word — not appealed), asking the VLM only about the
    /// specific charges each photo was rejected for. Clears flow back through
    /// applyThresholds, which drops cleared charges and lets the photo walk.
    func runAppealOnRejects() {
        guard !isRunning, !items.isEmpty else { return }
        // 文件损坏的不送：VLM 只能平反闭眼 / 虚焦 / 曝光（裁切、欠曝、过曝），坏文件送去也平反不了，白跑。
        let accused = items.filter { $0.verdict == .reject && overrides[$0.id] == nil
            && !$0.rejectReasons.isEmpty && !$0.fileCorrupt }
        guard !accused.isEmpty else {
            progressText = "没有可复审的自动废片"
            return
        }
        isRunning = true
        lastError = nil
        processBox.resetCancellation()
        let data = sessionDir
        let root = pythonRoot
        let box = processBox
        let count = accused.count
        let summaryBox = SummaryBox()
        let sleepGuard = longTasks.begin(.appeal)

        Task.detached { [weak self] in
            defer { sleepGuard.end() }  // 所有出口都放掉防睡眠（审查 S05c）
            guard let self else { return }
            guard await self.checkVLMServer() else {
                await MainActor.run { [weak self] in
                    self?.lastError = "Ollama 服务未运行 — 先点“启动服务” (模型: ollama pull \(Self.ollamaModel))"
                    self?.isRunning = false
                }
                return
            }
            await MainActor.run { [weak self] in self?.progressText = "复审 \(count) 张废片..." }
            let idsFile = data.appendingPathComponent("appeal_ids.txt")
            let reasonsFile = data.appendingPathComponent("appeal_reasons.json")
            do {
                try accused.map(\.id).joined(separator: "\n")
                    .write(to: idsFile, atomically: true, encoding: .utf8)
                let reasons = Dictionary(uniqueKeysWithValues: accused.map { ($0.id, Self.appealCharges($0)) })
                let json = try JSONSerialization.data(withJSONObject: reasons, options: [.sortedKeys])
                try json.write(to: reasonsFile)
            } catch {
                await MainActor.run { [weak self] in
                    self?.lastError = "写入复审清单失败: \(error.localizedDescription)"
                    self?.isRunning = false
                }
                return
            }
            let result = Self.runProcess(
                executable: Self.uvExecutable,
                arguments: ["run", "python", "layer2.py",
                            "--backend", "ollama", "--mode", "appeal",
                            "--base-url", "http://localhost:11434",
                            "--model", Self.ollamaModel,
                            "--manifest", data.appendingPathComponent("manifest.json").path,
                            "--layer1", data.appendingPathComponent("layer1_results.json").path,
                            "--out", data.appendingPathComponent("appeal_results.json").path,
                            "--no-layer1-filter",
                            "--ids-file", idsFile.path,
                            "--appeal-file", reasonsFile.path,
                            "--progress",
                            "--concurrency", "2"],
                cwd: root,
                box: box,
                onStdoutLine: { line in
                    if let s = Self.parseSummary(line) { summaryBox.set(s); return }
                    guard line.hasPrefix("PROGRESS ") else { return }
                    let parts = line.dropFirst("PROGRESS ".count).split(separator: "/")
                    guard parts.count == 2, let done = Int(parts[0]), let total = Int(parts[1]), total > 0 else { return }
                    Task { @MainActor [weak self] in
                        self?.progressText = "复审中 \(done)/\(total)..."
                        self?.progressFraction = Double(done) / Double(total)
                    }
                }
            )
            let summary = summaryBox.value
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.progressFraction = nil
                switch result {
                case .success:
                    let before = self.verdictCounts.reject
                    self.loadResults()
                    self.applyThresholds()
                    let freed = before - self.verdictCounts.reject
                    self.progressText = freed > 0 ? "复审完成: 平反 \(freed) 张" : "复审完成: 维持原判"
                    self.warnOnPartialVLMFailure(summary, label: "复审")
                    self.postResultsChanged(previewsChanged: false)
                case .failure(let message):
                    self.lastError = "复审失败 (服务在跑吗? 先点“启动服务”): \(message)"
                case .cancelled:
                    self.loadResults()
                    self.applyThresholds()
                    self.progressText = "复审已取消 (已完成的部分已保留)"
                }
                self.isRunning = false
            }
        }
    }

    /// Extracts "done/total" from progress messages like "分析中 15/210..." so both
    /// the native engine and the VLM subprocess feed the same progress bar.
    nonisolated static func parseFraction(_ message: String) -> Double? {
        guard let slash = message.firstIndex(of: "/") else { return nil }
        let before = message[..<slash].reversed().prefix(while: \.isNumber).reversed()
        let after = message[message.index(after: slash)...].prefix(while: \.isNumber)
        guard let done = Int(String(before)), let total = Int(String(after)), total > 0 else { return nil }
        return Double(done) / Double(total)
    }

    nonisolated static func runProcess(executable: String, arguments: [String], cwd: URL,
                                       box: ProcessBox? = nil,
                                       onStdoutLine: (@Sendable (String) -> Void)? = nil) -> Result<Void, Never>.ProcessOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        let pipe = Pipe()
        process.standardError = pipe
        let outPipe = Pipe()
        process.standardOutput = outPipe
        // 两个管道都必须边跑边排空，否则子进程写满缓冲区就永远阻塞在 write 上。
        let stderrCollector = OutputCollector()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            stderrCollector.append(chunk)
        }
        // print(..., flush=True) on the Python side writes whole lines per
        // write(), so splitting availableData on newlines is reliable enough
        // for short progress lines.
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let onStdoutLine, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") {
                onStdoutLine(String(line))
            }
        }
        do {
            try process.run()
            box?.set(process)
            defer { box?.set(nil) }
            process.waitUntilExit()
            outPipe.fileHandleForReading.readabilityHandler = nil
            pipe.fileHandleForReading.readabilityHandler = nil
            // handler 拆掉后管道里可能还剩最后一截
            if let tail = try? pipe.fileHandleForReading.readToEnd(), !tail.isEmpty {
                stderrCollector.append(tail)
            }
            if process.terminationStatus != 0 {
                if box?.wasCancelled == true { return .cancelled }
                let text = stderrCollector.text
                let message = text.isEmpty ? "exit \(process.terminationStatus)" : String(text.suffix(500))
                return .failure(message)
            }
            return .success
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    // MARK: - Results loading

    /// Photos in the manifest that have no usable layer1 row (decode failed,
    /// or the file was mid-copy when analyzed). They are invisible in the
    /// grid, so the count is shown permanently in the status bar — the
    /// one-time "N 张无法解析" toast after analysis was easy to miss.
    /// 以前只数 manifest 的 photos 里没有 layer1 结果的那几张，可真解不开的照片根本不进 photos、记在 photos_without_results 里，
    /// 这个数对它们恒为 0（审查 S19a / EC-01）；取消分析时还没轮到的也记在那里，第二天打开网格少一截、什么提示都没有。
    /// 现在三样都算：photos 里没结果的、photos 里那一行解不开的（EC-03）、photos_without_results。按 manifest 的顺序，不重复。
    @Published private(set) var unparsedNames: [String] = []
    var unparsedCount: Int { unparsedNames.count }
    /// RAW 配的 JPG / HEIF 坏了、按 RAW 判的那几张（状态栏常驻：关系到能不能格式化卡）。
    @Published private(set) var brokenPairNames: [String] = []
    /// 上一次分析没读进来的子文件夹（读不了的、链接进来的）：里面的照片这一场没算（状态栏常驻）。
    @Published private(set) var skippedFolders: [ImageLoader.SkippedFolder] = []

    /// 没进网格的照片（纯函数，--session-input-selftest 直接测）：`loadedIDs` 是进了网格的。解不开、又认不出 id 的行记成「manifest 第 N 行」。
    nonisolated static func unparsedNames(manifest: Manifest, loadedIDs: Set<String>) -> [String] {
        var seen = loadedIDs
        var out: [String] = []
        func add(_ name: String) {
            if seen.insert(name).inserted { out.append(name) }
        }
        for photo in manifest.photos { add(photo.id) }
        for (k, row) in manifest.undecodableRows.enumerated() { add(row.id ?? "manifest 里第 \(k + 1) 个解不开的行") }
        for row in manifest.photosWithoutResults ?? [] {
            if let id = row.id { add(id) }
        }
        return out
    }

    func loadResults() {
        loadResults(manifest: Self.readManifest(in: sessionDir))
    }

    /// 这一场的 manifest.json 按 loadResults 的结构读出来（读不到、解不开 = nil）。打开场次时读一遍，rebaseManifest、
    /// loadResults、remapOrphanKeys 共用（优化分析 NP6）。
    nonisolated static func readManifest(in sessionDir: URL) -> Manifest? {
        guard let data = try? Data(contentsOf: sessionDir.appendingPathComponent("manifest.json")) else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }

    /// `manifest` = readManifest 读好的（nil = 读不到、解不开：网格清空）。
    private func loadResults(manifest: Manifest?) {
        let decoder = JSONDecoder()

        guard let manifest else {
            items = []
            unparsedNames = []
            brokenPairNames = []
            skippedFolders = []
            rebuildGroupSizes()
            return
        }

        var l1ById: [String: Layer1Result] = [:]
        if let data = try? Data(contentsOf: sessionDir.appendingPathComponent("layer1_results.json")),
           let file = try? decoder.decode(Layer1File.self, from: data) {
            for r in file.results where r.error == nil { l1ById[r.id] = r }
        }

        var l2ById: [String: Layer2Result] = [:]
        if let data = try? Data(contentsOf: sessionDir.appendingPathComponent("layer2_results.json")),
           let file = try? decoder.decode(Layer2File.self, from: data) {
            for r in file.results where r.error == nil { l2ById[r.id] = r }
        }

        var appealById: [String: AppealResult] = [:]
        if let data = try? Data(contentsOf: sessionDir.appendingPathComponent("appeal_results.json")),
           let file = try? decoder.decode(AppealFile.self, from: data) {
            for r in file.results where r.error == nil { appealById[r.id] = r }
        }

        // 拍摄时间按字节拆、同一小时只请 DateFormatter 解两次（PP-05：以前逐张 DateFormatter，7980 张主线程 123 ms），
        // 结果和逐张 DateFormatter 一模一样（含夏令时切换那一小时，CaptureTimeParser 的注释）。
        var timeParser = CaptureTimeParser()

        var loaded = manifest.photos.enumerated().compactMap { index, photo -> BatchItem? in
            guard let l1 = l1ById[photo.id], let sharpness = l1.sharpness, let group = l1.burstGroup else { return nil }
            let l2 = l2ById[photo.id]
            var item = BatchItem(
                id: photo.id,
                previewPath: LabelStore.resolve(photo.previewPath, against: sessionDir),
                rawPath: photo.rawPath,
                decodePath: photo.decodePath ?? photo.rawPath,
                sharpness: sharpness,
                worstClipPct: max(l1.subjectHighlightClipPct ?? l1.highlightClipPct ?? 0,
                                  l1.subjectShadowClipPct ?? l1.shadowClipPct ?? 0),
                eyeClosed: l1.eyeClosed,
                faceQuality: l1.faceQuality,
                faceCount: l1.faceCount ?? (l1.faceFound == true ? 1 : 0),
                faceBbox: l1.faceBbox,
                faceAreaPct: l1.faceAreaPct,
                faces: l1.faces ?? [],
                burstGroup: group,
                expressionScore: l2?.expressionScore ?? appealById[photo.id]?.expressionScore,
                vlmReject: l2?.rejectRecommended ?? false,
                vlmCompositionIssues: l2?.compositionIssues ?? [],
                vlmReason: l2?.reason,
                appealClosedEyes: appealById[photo.id]?.closedEyes,
                appealSubjectSharp: appealById[photo.id]?.subjectSharp,
                appealIntentionalExposure: appealById[photo.id]?.intentionalExposure,
                appealReason: appealById[photo.id]?.reason,
                captureTime: photo.captureTime.flatMap { timeParser.date(from: $0) },
                exif: photo.exif,
                horizonDeg: l1.horizonDeg
            )
            item.order = index
            item.camera = photo.camera
            item.bodySerial = photo.bodySerial
            item.fileCorrupt = l1.fileCorrupt ?? false
            item.brokenPairPath = photo.brokenJpgPath
            item.faceLuma = l1.faceLuma
            item.frameLuma = l1.frameLuma
            item.frameLumaP99 = l1.frameLumaP99
            item.captureSubsec = l1.captureSubsec
            item.sharpnessScope = l1.sharpnessScope
            item.focus = l1.focusRatio.map { $0 * Self.focusScale }
            return item
        }
        Self.applyBodyClock(&loaded, offsets: bodyOffsets)
        Self.assignChapters(&loaded)
        Self.assignTakes(&loaded, gapSec: takeGapSec)
        Self.sort(&loaded, by: sortOrder)
        items = loaded
        unparsedNames = Self.unparsedNames(manifest: manifest, loadedIDs: Set(loaded.map(\.id)))
        brokenPairNames = loaded.filter { $0.brokenPairPath != nil }.map(\.id)
        skippedFolders = manifest.skippedFolders ?? []
        rebuildGroupSizes()
        backfillBodySerials(manifest.photos)
    }

    // MARK: - Chapters (coverage protection)

    /// A shooting pause longer than this starts a new chapter (仪式→晚宴...).
    static let chapterGapSec: TimeInterval = 15 * 60

    /// Works on a local array: element-wise writes into the @Published `items`
    /// fired one objectWillChange per photo.
    private static func assignChapters(_ array: inout [BatchItem]) {
        let datedIndices = array.indices
            .filter { array[$0].captureTime != nil }
            .sorted { array[$0].captureTime! < array[$1].captureTime! }
        var chapter = 0
        var prevTime: Date?
        for idx in datedIndices {
            let t = array[idx].captureTime!
            if let prev = prevTime, t.timeIntervalSince(prev) > chapterGapSec {
                chapter += 1
            }
            array[idx].chapter = chapter
            prevTime = t
        }
        // Undated photos join chapter 0 rather than spawning fake chapters.
    }

    // MARK: - Takes (场)

    /// 按拍摄时间把连续按快门的一串切成「场」，每台机身各切各的。
    ///
    /// 和 assignChapters 是同一套形状，只是粒度细一级（章节 15 分钟 / 场 ~8 秒），
    /// 三层：章节 > 场 > 近似重复(burstGroup)。
    ///
    /// 只看时间不看画面：phash 在这个尺度上判别力已经饱和（见 BatchItem.take 的
    /// 注释）。真正需要画面信号来拦的，是"没停快门就转向另一个主体"——但那种
    /// 情况下机身和时间通常也一起变，先不为它加复杂度。
    ///
    /// 没有拍摄时间的照片（EXIF 缺失）各自成场，不会被塞进邻居那一堆。
    ///
    /// 切完再**按开始时间统一重新编号**：分桶是按机身的，边切边编会编成
    /// "A 机全部的场，然后 B 机全部的场"，堆栈网格按 take 排序就变成两台机器
    /// 各排一段，时间线整个乱掉 —— 而按机身分桶本来就是为双机位加的。
    static func assignTakes(_ array: inout [BatchItem], gapSec: Double) {
        var segments: [(start: Date, members: [Int])] = []
        // 按机身分桶：双机位同一秒的两张是两个角度，不是重复。同型号的两台靠序列号分开（BatchItem.body）。
        let byCamera = Dictionary(grouping: array.indices.filter { array[$0].captureTime != nil },
                                  by: { array[$0].body })
        for key in byCamera.keys.sorted() {
            let indices = byCamera[key]!.sorted { array[$0].captureTime! < array[$1].captureTime! }
            var current: [Int] = []
            var prevTime: Date?
            for idx in indices {
                let t = array[idx].captureTime!
                if let prev = prevTime, t.timeIntervalSince(prev) <= gapSec {
                    current.append(idx)
                } else {
                    if !current.isEmpty { segments.append((array[current[0]].captureTime!, current)) }
                    current = [idx]
                }
                prevTime = t
            }
            if !current.isEmpty { segments.append((array[current[0]].captureTime!, current)) }
        }
        segments.sort { $0.start < $1.start }
        var take = 0
        for segment in segments {
            take += 1
            for idx in segment.members { array[idx].take = take }
        }
        // 没有拍摄时间的排在最后，各自成场。
        for idx in array.indices where array[idx].captureTime == nil {
            take += 1
            array[idx].take = take
        }
    }

    // MARK: - 机身（双机位）与按机身对时

    /// 每张的机身 key（CameraBody.keys，按这一场全部照片一起算）+ 这台机身的对时偏移。
    /// captureTime 里原来带着的偏移先减掉再加新的：重复调用、换偏移都不会越加越多。
    static func applyBodyClock(_ array: inout [BatchItem], offsets: [String: Int]) {
        let keys = CameraBody.keys(models: array.map(\.camera), serials: array.map(\.bodySerial))
        let slots = offsets.isEmpty ? [:] : bodyOffsetSlots(array, keys: keys, stored: offsets)
        for i in array.indices {
            array[i].body = keys[i]
            let offset = slots[keys[i]]?.seconds ?? 0
            guard offset != array[i].clockOffset else { continue }
            array[i].captureTime = array[i].captureTime?.addingTimeInterval(Double(offset - array[i].clockOffset))
            array[i].clockOffset = offset
        }
    }

    /// 一台机身的偏移在 body_offsets.json 里存在哪、现在用的是多少。
    struct BodyOffsetSlot {
        /// 改偏移时写到这个 key 下：读得到序列号就是「型号 #序列号」（和这一场有几台同型号无关），读不到就是型号。
        let home: String
        let seconds: Int
        /// 这次是从哪个 key 读到的（nil = 没对过）。和 home 不同 = 借的纯型号那条。
        let source: String?
    }

    /// 机身 key → 偏移存在哪、用多少。机身 key 会跟着这一场的照片变：老场次补上序列号、或者后来又拷进
    /// 一台同型号的，两台才分开（「X-T50」→「X-T50 #5B008966」「X-T50 #SECOND-BODY-0002」）；同型号一台的
    /// 照片全进了废纸篓，剩下那台又退回「X-T50」。所以存的时候只要有序列号就带上，查的时候自己名下没有，
    /// 再认没读到序列号时存的纯型号（那时两台算一台，对的就是两台一起）—— 对过的时不会因为 key 变了悄悄丢掉。
    static func bodyOffsetSlots(_ array: [BatchItem], keys: [String], stored: [String: Int]) -> [String: BodyOffsetSlot] {
        var model: [String: String] = [:]
        var serial: [String: String] = [:]
        for (item, key) in zip(array, keys) {
            model[key] = item.camera ?? ""
            if let s = item.bodySerial, !s.isEmpty { serial[key] = s }
        }
        var slots: [String: BodyOffsetSlot] = [:]
        for (key, m) in model {
            let home = serial[key].map { "\(m) #\($0)" } ?? key
            var sources = [home]
            // 纯型号那条归这台：它自己就叫纯型号，或者这一场没有叫纯型号的机身（没序列号的那几张）。
            if home != m && (key == m || model[m] == nil) { sources.append(m) }
            let source = sources.first { stored[$0] != nil }
            slots[key] = BodyOffsetSlot(home: home, seconds: source.flatMap { stored[$0] } ?? 0, source: source)
        }
        return slots
    }

    /// 状态栏「N 台机身」和对时面板里的一行。
    struct BodyInfo: Identifiable {
        let key: String
        let name: String
        let count: Int
        /// 对时之后的第一张 / 最后一张（没有拍摄时间的不算）。
        let first: Date?
        let last: Date?
        let offset: Int
        let slot: BodyOffsetSlot
        var id: String { key }
    }

    /// 这一场的机身，照片多的在前（第一台当主机位：「对成同一时刻」以它为准）。没有型号的不算一台。
    private(set) var bodies: [BodyInfo] = []

    private static func bodySummary(_ items: [BatchItem], offsets: [String: Int]) -> [BodyInfo] {
        let byBody = Dictionary(grouping: items.filter { !$0.body.isEmpty }, by: \.body)
        let names = CameraBody.displayNames(byBody.map { key, members in
            let model = members[0].camera ?? ""
            return (key, model, key == model ? "" : members[0].bodySerial ?? "")
        })
        let slots = bodyOffsetSlots(items, keys: items.map(\.body), stored: offsets)
        let infos = byBody.map { key, members -> BodyInfo in
            let times = members.compactMap(\.captureTime)
            let slot = slots[key] ?? BodyOffsetSlot(home: key, seconds: 0, source: nil)
            return BodyInfo(key: key, name: names[key] ?? key, count: members.count,
                            first: times.min(), last: times.max(), offset: slot.seconds, slot: slot)
        }
        return infos.sorted { $0.count != $1.count ? $0.count > $1.count : $0.key < $1.key }
    }

    /// 按机身对时（body_offsets.json：机身 → 秒，key 见 BodyOffsetSlot.home）。没对过 = 空，文件也不写。
    private(set) var bodyOffsets: [String: Int] = [:]
    private var bodyOffsetsPath: URL { sessionDir.appendingPathComponent("body_offsets.json") }

    private func loadBodyOffsets() {
        persistRefused.remove(.bodyOffsets)
        refusedDirty.remove(.bodyOffsets)
        backedUpPaths.remove(bodyOffsetsPath.path)
        var stored: [String: Int] = [:]
        switch SessionFiles.read([String: Int].self, at: bodyOffsetsPath) {
        case .missing:
            break
        case .ok(let offsets):
            stored = offsets
        case .corrupt(let moved?):
            addDataNotice("\(sessionLabel)的机身对时 body_offsets.json 解不开（被手改过或写坏了），原件已挪成 " +
                          "\(moved.lastPathComponent)，这一场先按没对过时显示（章节、拍摄顺序可能和上次不一样）")
        case .corrupt(nil):
            refusePersist(.bodyOffsets, "\(sessionLabel)的机身对时 body_offsets.json 解不开、也挪不开，为免覆盖，这一场的对时先不存盘" +
                          "（修好或移走这个文件后重新打开这一场）")
        case .unreadable(let why):
            refusePersist(.bodyOffsets, "\(sessionLabel)的机身对时 body_offsets.json 读不出来（\(why)），为免覆盖，这一场的对时先不存盘" +
                          "（重新打开这一场再读一次）")
        }
        // 手改坏的、超过 ±48 小时的不认（不用 abs：Int.min 取绝对值会崩）。
        let allowed = -BodyClock.maxOffset...BodyClock.maxOffset
        bodyOffsets = stored.filter { allowed.contains($0.value) }
    }

    private func saveBodyOffsets() { persist(.bodyOffsets) }

    private func writeBodyOffsets() throws {
        backupOnce(bodyOffsetsPath)
        if bodyOffsets.isEmpty {
            try SessionFiles.remove(bodyOffsetsPath)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(bodyOffsets).write(to: bodyOffsetsPath, options: .atomic)
    }

    /// 改对时偏移（机身 key → 秒，一台或几台一起）：一条撤销记录、一次保存，然后整场重排时间。
    /// 0 = 去掉这台的偏移。和现在一样的不算改（面板里什么都没改按「完成」不留撤销记录）。
    func setBodyOffsets(_ changes: [String: Int]) {
        let byKey = Dictionary(uniqueKeysWithValues: bodies.map { ($0.key, $0) })
        let effective = changes.filter { key, seconds in (byKey[key]?.offset ?? 0) != seconds }
        guard !effective.isEmpty else { return }
        var next = bodyOffsets
        // 借纯型号那条的先改存到自己名下：不然把这台改成 0（删掉这一条）又会借回纯型号的偏移。
        for body in bodies {
            guard let source = body.slot.source, source != body.slot.home else { continue }
            next[source] = nil
            next[body.slot.home] = body.offset
        }
        for (key, seconds) in effective { next[byKey[key]?.slot.home ?? key] = seconds == 0 ? nil : seconds }
        guard next != bodyOffsets else { return }
        pushUndoStep(.bodyOffsets(bodyOffsets))
        restoreBodyOffsets(next)
    }

    private func restoreBodyOffsets(_ offsets: [String: Int]) {
        bodyOffsets = offsets
        saveBodyOffsets()
        // 章节号可能整体挪了：留着「只看第 3 章」会悄悄换成另一章。
        chapterFilter = nil
        reflowCaptureTimes(items)
    }

    /// 机身 key 或对时偏移变了：重算拍摄时间，章节、场、排序、时间轴跟着重来。判决规则不看时间，
    /// 但精选提名按场 —— 场变了提名跟着变，所以要重判一遍。
    private func reflowCaptureTimes(_ array: [BatchItem]) {
        var updated = array
        Self.applyBodyClock(&updated, offsets: bodyOffsets)
        Self.assignChapters(&updated)
        Self.assignTakes(&updated, gapSec: takeGapSec)
        Self.sort(&updated, by: sortOrder)
        items = updated
        rebuildGroupSizes()
        applyThresholds()
    }

    /// 「把这两张对成同一时刻」：两台机身同一瞬间各拍的一张（同一次闪光、同一个动作）。以 bodies 里
    /// 排在前面的（照片多的）为准，算出另一台的新偏移。同一台、没有型号、没有拍摄时间的、
    /// 算出来超过 ±48 小时的（BodyClock.maxOffset，多半选错了照片）= nil。
    func alignment(_ a: String, _ b: String) -> (reference: BodyInfo, moved: BodyInfo, offset: Int)? {
        guard let x = item(withID: a), let y = item(withID: b), x.body != y.body,
              let rx = bodies.firstIndex(where: { $0.key == x.body }),
              let ry = bodies.firstIndex(where: { $0.key == y.body }) else { return nil }
        let (ref, moved) = rx < ry ? (x, y) : (y, x)
        guard let tRef = ref.captureTime, let tMoved = moved.captureTime else { return nil }
        // 先用 Double 算、卡住范围再转 Int：转换本身不会溢出。
        let offset = Double(moved.clockOffset) + tRef.timeIntervalSince(tMoved).rounded()
        guard abs(offset) <= Double(BodyClock.maxOffset) else { return nil }
        return (bodies[min(rx, ry)], bodies[max(rx, ry)], Int(offset))
    }

    /// 正在后台补序列号的场次（同一场别重复起）。
    private var serialBackfillSession: URL?

    /// 这一版之前分析的场次，manifest 里没有机身序列号：照片文件夹还在的话只读文件头补上（不解码、
    /// 不重新分析），写回 manifest，下次打开不用再读。补出同型号两台机身才重新分场、排序；单机身、
    /// 不同型号的补完 key 还是型号，什么都不动。界面上在后台读（3000 张 RAW 在移动硬盘上要好几秒），
    /// 无头模式读完再往下走，输出才确定。
    private func backfillBodySerials(_ photos: [Photo]) {
        let missing = photos.filter { $0.bodySerial == nil }.map { (id: $0.id, path: $0.decodePath ?? $0.rawPath) }
        guard !missing.isEmpty, serialBackfillSession != sessionDir,
              let dir = photoDir, FileManager.default.fileExists(atPath: dir.path) else { return }
        let target = sessionDir
        serialBackfillSession = target
        if AppRuntime.headless {
            finishSerialBackfill(Self.readBodySerials(missing), sessionDir: target)
            return
        }
        Task.detached(priority: .utility) { [weak self] in
            let found = Self.readBodySerials(missing)
            await MainActor.run { [weak self] in self?.finishSerialBackfill(found, sessionDir: target) }
        }
    }

    /// id → 序列号（"" = 读得了、没有；文件读不了的不在结果里，下次打开再补）。
    nonisolated private static func readBodySerials(_ photos: [(id: String, path: String)]) -> [String: String] {
        var serials = [String?](repeating: nil, count: photos.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: photos.count) { i in
            let serial = ImageLoader.bodySerial(of: URL(fileURLWithPath: photos[i].path))
            lock.lock(); serials[i] = serial; lock.unlock()
        }
        var found: [String: String] = [:]
        for (i, photo) in photos.enumerated() { if let s = serials[i] { found[photo.id] = s } }
        return found
    }

    private func finishSerialBackfill(_ found: [String: String], sessionDir target: URL) {
        if serialBackfillSession == target { serialBackfillSession = nil }
        // 读的时候换了场次，或者开始重新分析了（引擎自己会补、会重写 manifest）：这份作废。
        guard target == sessionDir, !isRunning, !found.isEmpty else { return }
        let url = target.appendingPathComponent("manifest.json")
        if let data = try? Data(contentsOf: url),
           var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let photos = JSONRows.objects(json["photos"]) {
            json["photos"] = photos.map { entry -> [String: Any] in
                guard entry["body_serial"] == nil, let id = entry["id"] as? String, let serial = found[id] else { return entry }
                var entry = entry
                entry["body_serial"] = serial
                return entry
            }
            if let out = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
                try? out.write(to: url, options: .atomic)
            }
        }
        var updated = items
        for i in updated.indices {
            if let serial = found[updated[i].id] { updated[i].bodySerial = serial }
        }
        let keys = CameraBody.keys(models: updated.map(\.camera), serials: updated.map(\.bodySerial))
        guard keys != items.map(\.body) else { return }
        reflowCaptureTimes(updated)
    }

    /// Recomputed on every status-bar render — DateFormatter construction is
    /// milliseconds-expensive, so it must not happen per call.
    /// 固定格式必须钉 en_US_POSIX：系统偏好 12 小时制时 "HH" 会变成「下午5」，时间轴上
    /// 一段写成「上午8:32-下午5:08」，又长又被截断。
    static let chapterTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    /// 时间轴上这张照片算哪一段。没有拍摄时间的照片在数据上归章节 0（assignChapters
    /// 不给它们造假章节），可网格把它们排在最后 —— 时间轴上也单独一段放最后，
    /// 别让它们混进第一章的张数和时间里。
    static func timelineChapter(of item: BatchItem) -> Int {
        item.captureTime == nil ? ChapterSegment.undatedID : item.chapter
    }

    /// One timeline segment per chapter: size + verdict makeup + time range.
    /// Backs the clickable chapter bar above the grid (empty unless the shoot
    /// actually has 2+ chapters).
    struct ChapterSegment: Identifiable, Equatable {
        /// 没有拍摄时间的那一段的编号（排在最后）。
        static let undatedID = -1

        let chapter: Int
        let count: Int
        let pick: Int
        let usable: Int
        let reject: Int
        /// 这一章第一张 / 最后一张的拍摄时间（无时间那段为 nil）。
        let start: Date?
        let end: Date?
        let timeRange: String
        /// 留下的张数低于「每章节最少保留」。和 allRejected 分开：那个驱动时间轴
        /// 上的红色"全灭"块，这个只是橙色提醒。
        let underMin: Bool
        /// 这一章里还没定的连拍场数（定义同 isPendingTake）。
        let pendingTakes: Int
        /// 悬停卡片上的代表照片（预览路径，最多 4 张）：精选优先、再可用，各自按评分 —— 和照片 App
        /// 按日期分组时给的那几张缩略图一样，一眼认出是仪式还是晚宴。
        let covers: [String]
        var id: Int { chapter }
        var allRejected: Bool { pick + usable == 0 }
        var undated: Bool { chapter == Self.undatedID }
    }

    private static func coverRank(_ v: Verdict) -> Int {
        switch v {
        case .pick: return 2
        case .usable: return 1
        case .reject: return 0
        }
    }

    /// Segments plus the all-rejected warnings in one pass (they used to be two
    /// computed properties doing the same grouping on every render). Warnings:
    /// chapters where culling left NOTHING — losing a whole scene is a delivery
    /// accident, a few extra keepers is just waste.
    /// `inBurst`：按 items 下标，这张有没有近似重复（组里不止它一张）。
    private static func chapterSegment(_ chapter: Int, members: [Int], in items: [BatchItem], inBurst: [Bool], minKeepers: Int,
                                       pending: Int) -> ChapterSegment {
        // 按下标就地读字段（以前把每张 BatchItem 拷进各章的数组再拷出来，8000 张的场次改一次判 14 ms 花在这）。
        var start: Date?, end: Date?
        var pick = 0, usable = 0, reject = 0
        // 代表照片：线性挑前 4（每次滑杆都会重算，别为它整章排序）。
        var top: [Int] = []
        // 和场内名次同一道锐度门（scoreOrder）：一场没有精选时（人工改判过、只剩一张没淘汰…），近似重复组里糊一截的那张
        // 不当代表。参照只在没淘汰的里找；整章算一次，不在下面的比较里算；落单的照片不用过（inBurst）。
        let soft = softerInBurst(members.filter { inBurst[$0] && items[$0].verdict != .reject }, in: items)
        func key(_ i: Int) -> (Int, Int, Double, Double) {
            // = rankKey，不拷整张
            (items[i].expressionScore ?? -1, soft.contains(i) ? 0 : 1, items[i].faceQuality ?? -1, items[i].sharpness)
        }
        func better(_ a: Int, _ b: Int) -> Bool {
            let ra = coverRank(items[a].verdict), rb = coverRank(items[b].verdict)
            return ra != rb ? ra > rb : key(a) > key(b)
        }
        for member in members {
            if let time = items[member].captureTime {
                if start == nil || time < start! { start = time }
                if end == nil || time > end! { end = time }
            }
            switch items[member].verdict {
            case .pick: pick += 1
            case .usable: usable += 1
            case .reject: reject += 1
            }
            // 每场最多一张：前 4 名很可能是同一个连拍的 4 帧，那样卡片上四张长得一样。
            let take = items[member].take
            if let same = top.firstIndex(where: { items[$0].take == take }) {
                guard better(member, top[same]) else { continue }
                top.remove(at: same)
            } else if top.count >= 4, !better(member, top[top.count - 1]) {
                continue
            }
            let at = top.firstIndex { better(member, $0) } ?? top.count
            top.insert(member, at: at)
            if top.count > 4 { top.removeLast() }
        }
        let range = start.map { "\(chapterTimeFormatter.string(from: $0))-\(chapterTimeFormatter.string(from: end!))" } ?? ""
        let keepers = pick + usable
        let undated = chapter == ChapterSegment.undatedID
        return ChapterSegment(chapter: chapter, count: members.count,
                              pick: pick, usable: usable, reject: reject,
                              start: start, end: end, timeRange: range,
                              // 无时间的那堆不是一个场景，「整章全灭」的漏交保护不适用。
                              underMin: !undated && keepers > 0 && keepers < minKeepers,
                              pendingTakes: pending,
                              covers: top.map { items[$0].previewPath })
    }

    private static func chapterWarnings(_ segments: [ChapterSegment], minKeepers: Int) -> [String] {
        var warnings: [String] = []
        for segment in segments where segment.chapter != ChapterSegment.undatedID {
            let where_ = "章节\(segment.chapter + 1)\(segment.timeRange.isEmpty ? "" : " (\(segment.timeRange))")"
            if segment.allRejected {
                warnings.append("\(where_) 的 \(segment.count) 张全部被淘汰")
            } else if segment.underMin {
                warnings.append("\(where_) 只留了 \(segment.pick + segment.usable) 张 (<\(minKeepers))")
            }
        }
        return warnings
    }

    // MARK: - Keeper-rate stats (拍摄复盘)

    struct StatBucket: Identifiable {
        let label: String
        let total: Int
        let keepers: Int
        var id: String { label }
        var ratePct: Int { total > 0 ? Int(Double(keepers) / Double(total) * 100) : 0 }
    }

    private func buckets(_ groups: [(String, [BatchItem])]) -> [StatBucket] {
        groups.compactMap { label, members in
            guard members.count >= 3 else { return nil }  // too few to mean anything
            return StatBucket(label: label, total: members.count,
                              keepers: members.filter { $0.verdict != .reject }.count)
        }
    }

    var focalStats: [StatBucket] {
        let groups = Dictionary(grouping: items.filter { $0.exif?.focal35 != nil }) { item -> String in
            let f = item.exif!.focal35!
            switch f {
            case ..<25: return "≤24mm"
            case 25...50: return "25-50mm"
            case 51...85: return "51-85mm"
            case 86...135: return "86-135mm"
            default: return ">135mm"
            }
        }
        return buckets(groups.sorted { $0.key < $1.key })
    }

    var isoStats: [StatBucket] {
        let groups = Dictionary(grouping: items.filter { $0.exif?.iso != nil }) { item -> String in
            let iso = item.exif!.iso!
            switch iso {
            case ..<401: return "≤400"
            case 401...1600: return "401-1600"
            case 1601...6400: return "1601-6400"
            default: return ">6400"
            }
        }
        return buckets(groups.sorted { $0.key < $1.key })
    }

    // MARK: - Contact sheet (客户选片确认)

    /// Single-file HTML gallery of the picks — numbered, with ids, sendable over
    /// WeChat as one file. Preview JPEGs are embedded base64 (re-encoded at 800px/q0.72).
    /// 客户在页面上点选、「复制我的选择」发回文件名清单（见 ProofSheetPage）；这次导出的照片顺序
    /// 记进 proof_sheets.json，客户只回编号时按对的那张表认。`ids` 给定时只导这几张（选中的照片，
    /// 大场次分批发），否则按判决选。`quota` = 套餐张数（页面上「已选 12 / 30 张」，选超了只提示；nil = 不限），
    /// 跟着这张表记下来，导入客户选择时说超没超。`watermark` = 每张小样上画的角标（水印页的签名 / 文字，主线程拍好的
    /// 快照）；nil = 不画，和以前一模一样。水印只画在内存里那张 800px 上，预览文件不动。
    func exportContactSheet(to url: URL, includeUsable: Bool, ids: [String]? = nil, quota: Int? = nil,
                            watermark: ProofWatermark? = nil) {
        guard !isRunning else { return }
        let wanted = ids.map(Set.init)
        let chosen = items.filter { item in
            if let wanted { return wanted.contains(item.id) }
            return item.verdict == .pick || (includeUsable && item.verdict == .usable)
        }.map { (id: $0.id, previewPath: $0.previewPath, pick: $0.verdict == .pick, original: $0.decodePath,
                 faces: Self.proofFaceBoxes($0)) }
        guard !chosen.isEmpty else {
            lastError = "没有可导出的照片"
            return
        }
        // 存储卡上的一场（审查 S07，和 exportJPEGs 一样）：确认表的 HTML 不写到卡上 —— 以为发给客户的那份存在电脑上，格式化卡就没了。
        if let why = cardDestinationRefusal(url) {
            lastError = why
            return
        }
        isRunning = true
        lastError = nil
        cancelFlag = AnalysisEngine.CancelFlag()
        let flag = cancelFlag
        let title = photoDir?.lastPathComponent ?? ""
        let total = chosen.count
        let scope = ids != nil ? "选中的照片" : (includeUsable ? "精选 + 可用" : "仅精选")
        let sheetID = ProofSheet.newID()

        // Off the main thread: reading + base64-encoding hundreds of ~190KB
        // previews took seconds of beachball. The 1024px previews are
        // re-encoded at 800px/q0.72 so a 300-photo sheet stays WeChat-sized.
        Task.detached(priority: .userInitiated) { [weak self] in
            // 每张：800px 小样 + 从原片裁的脸部特写（GP-03，要解原片：4 路并行，完了按原来的顺序拼）。
            var results = [(sample: Data, faces: ProofFaceCrops.Result)?](repeating: nil, count: total)
            await withTaskGroup(of: (Int, Data?, ProofFaceCrops.Result).self) { group in
                var next = 0
                func addNext() {
                    guard next < total, !flag.isSet else { return }
                    let index = next
                    let item = chosen[index]
                    next += 1
                    group.addTask {
                        guard let data = Self.contactSheetJPEG(path: item.previewPath, watermark: watermark,
                                                               original: item.original)
                        else { return (index, nil, ProofFaceCrops.Result()) }
                        return (index, data, ProofFaceCrops.make(original: item.original, faces: item.faces,
                                                                 watermark: watermark))
                    }
                }
                for _ in 0..<Self.proofSheetWorkers { addNext() }
                var done = 0
                for await (index, data, faces) in group {
                    if let data { results[index] = (data, faces) }
                    done += 1
                    let doneNow = done
                    if doneNow % 20 == 0 || doneNow == total {
                        await MainActor.run { [weak self] in
                            self?.progressText = "生成选片确认表 \(doneNow)/\(total)..."
                            self?.progressFraction = Double(doneNow) / Double(total)
                        }
                    }
                    addNext()
                }
            }
            var cells = ""
            // 真正放进表里的（预览读不出来的跳过）：编号 #n 就是这里的第 n 张，记进 proof_sheets.json。
            var shown: [String] = []
            var withFaces = 0
            var originalsMissing = 0
            for (index, item) in chosen.enumerated() {
                guard let result = results[index] else { continue }
                shown.append(item.id)
                if !result.faces.crops.isEmpty { withFaces += 1 }
                if result.faces.originalMissing { originalsMissing += 1 }
                cells += ProofSheetPage.cell(number: shown.count, id: item.id, pick: item.pick, jpeg: result.sample,
                                             faces: result.faces.crops)
            }
            results.removeAll()
            let dateString = DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .none)
            let html = ProofSheetPage.html(title: title, sheetID: sheetID, count: shown.count,
                                           date: dateString, cells: cells, quota: quota)
            let cancelled = flag.isSet
            // 带水印却一张都没画上（多半是只开了 EXIF 文字、原片全都读不到）：不写一张空的确认表、不记表。
            let nothingMarked = watermark != nil && shown.isEmpty
            var writeError: String?
            if !cancelled && !nothingMarked {
                do { try html.write(to: url, atomically: true, encoding: .utf8) }
                catch { writeError = error.localizedDescription }
            }
            let failure = writeError
            let bytes = Int64(html.utf8.count)
            let sheet = ProofSheet(id: sheetID, date: Date(), scope: scope, ids: shown,
                                   lists: ProofSheet.lists(quota: quota))
            let skipReason = watermark?.skipReason ?? ""
            // 「· 脸部特写 18 张」；原片读不到的（外接盘没插）没加特写，照常导出，说一句。
            let faceNote = (withFaces > 0 ? " · 脸部特写 \(withFaces) 张" : "")
                + (originalsMissing > 0 ? "（\(originalsMissing) 张原片读不到，没加特写）" : "")
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.progressFraction = nil
                self.isRunning = false
                if cancelled {
                    self.progressText = "已取消导出选片确认表"
                } else if nothingMarked {
                    self.progressText = "选片确认表没导出（带水印）"
                    self.lastError = "选片确认表没导出：\(total) 张都没画上水印（\(skipReason)）"
                } else if let failure {
                    self.lastError = "联系表导出失败: \(failure)"
                } else {
                    self.recordProofSheet(sheet)
                    let marked = watermark == nil ? "" : "（带水印）"
                    self.progressText = "选片确认表已导出\(marked): \(sheet.ids.count) 张 · \(Self.sizeText(bytes)) → \(url.lastPathComponent)"
                        + faceNote
                    if bytes > ProofSheetPage.largeBytes { self.lastError = ProofSheetPage.largeNote(bytes) }
                    // 带水印时少了的（预览读不出来、水印画不上）说出来：不悄悄少几张。
                    if watermark != nil, sheet.ids.count < total {
                        let missing = "有 \(total - sheet.ids.count) 张没放进确认表（\(skipReason)）"
                        self.lastError = [self.lastError, missing].compactMap { $0 }.joined(separator: "；")
                    }
                }
            }
        }
    }

    /// 确认表并行做几张（脸部特写要解原片，多半解一半：4 路，和交付导出「一半以内」那档一样）。
    nonisolated static let proofSheetWorkers = 4

    /// 确认表裁脸部特写用的人脸框（归一化、左上原点、转正后的图）：每张主体脸；老结果没有 faces 的用主脸那一个。
    nonisolated static func proofFaceBoxes(_ item: BatchItem) -> [[Double]] {
        let all = item.faces.map(\.bbox).filter { $0.count == 4 }
        if !all.isEmpty { return all }
        return item.faceBbox.map { $0.count == 4 ? [$0] : [] } ?? []
    }

    /// 确认表里的一张：预览缩到 800px、q0.72。`watermark` 给了就在这张内存里的小样上画（`original` = 原片，水印按它换算
    /// 边距、读 EXIF），画不上 = nil（这张不放，不放没水印的）；预览文件只读。
    nonisolated static func contactSheetJPEG(path: String, watermark: ProofWatermark? = nil, original: String = "") -> Data? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 800,
              ] as CFDictionary) else { return nil }
        var cg = thumb
        if let watermark {
            guard let marked = watermark.apply(to: thumb, original: original) else { return nil }
            cg = marked
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: - Live verdict computation (port of rate.py logic)

    // Eye thresholds. The main rule is RELATIVE: within a burst group, an eye is
    // closed if its EAR falls below 70% of the group's best — each person's own
    // open-eye shape is the baseline, so narrow eyes stop reading as blinks.
    /// Fraction of the group's best EAR below which an eye counts as closed.
    static let earRelativeFactor = 0.7
    /// Unconditional closed floor — catches the relative rule's blind spot where
    /// the WHOLE burst is blinks (group best is itself a closed eye).
    static let earAbsoluteFloor = 0.08
    /// Unconditionally open above this — guards the opposite blind spot, where a
    /// wide-open group best (0.4+) drags the 70% line up into open-eye territory.
    /// 0.22 → 0.20（优化分析 2026-11-18 VQ-05）：EAR 改成按两眼连线转平再量以后，photot 21 张睁眼读数从 0.262–0.553
    /// 变成 0.217–0.440，最低的是 DSCF7214（0.217，眼睛往下看、眼皮压低，和 7211–7216 同一组姿势，不是眨眼）。
    /// 0.22 落进了睁眼的范围里：7214 这样的一帧要是和一张看镜头的（0.36–0.44，线 0.25–0.31）连拍成组，会被判闭眼。
    /// 同一姿势相邻两帧的读数差 0.005–0.02（7211/7212、7215/7216、7222/7223），0.20 给最低的睁眼留约 8% 的余量
    /// （以前 0.22 对转平前最低的 0.262 留 16%）。代价：连拍组里 0.20–0.22 的半眨眼不再判闭眼 —— 往下看和半眨眼
    /// 在这一段分不开，两边都没有真片。全闭的眼（FaceAnalyzer 注释：0.12 以下）不经过这条线，地板、单张线、组内相对线照样抓。
    static let earOpenGuard = 0.20
    /// Absolute fallback when the group has no siblings to compare against
    /// (same value the engine bakes into its legacy boolean).
    static let earSingleThreshold = 0.15
    /// Faces smaller than this fraction of the frame are EAR-immune: too few
    /// pixels for reliable eye landmarks (全景里的小人闭不闭眼看不清也不该杀片).
    /// 0.3% area ≈ a 170px face box on the 3072px analysis decode — measured
    /// floor of readable landmarks. NOT the plan's original 2%: on the real test
    /// set every normal environmental portrait sits at 0.4-1.5% area, so a 2%
    /// floor would have immunized ALL of them and killed eye detection outright.
    static let minEarFaceAreaPct = FaceAnalyzer.smallFaceAreaPct
    /// 合影小脸在原图分辨率上重量过 EAR 的（earFullRes），免检线放到 0.05%：4000 万像素的原图上
    /// 这么大的脸约 140px 见方，和 3072 分析图上 0.3% 的脸一样多像素（引擎那边按像素数把关）。
    static let minFullResEarFaceAreaPct = 0.0005

    /// 这张脸太小、眼睛读不准，闭眼判定跳过它。PickSession 的眯眼 / 最佳眼睛也用这一条。
    static func earImmune(_ face: FaceInfo) -> Bool {
        guard let area = face.areaPct else { return false }
        return area < (face.earFullRes == true ? minFullResEarFaceAreaPct : minEarFaceAreaPct)
    }
    /// Quality is judged group-relative too: suspect only when this far below
    /// the group's best FaceCaptureQuality (its designed use — ranking captures
    /// of the same subject). No global kill-line for grouped photos.
    static let qualityGroupGap = 0.15

    /// Photo-level EAR for group comparison: the WORST eye among faces big
    /// enough to judge. nil = no judgment possible (legacy data without raw
    /// EARs, or every face under the size floor).
    static func effectiveEar(_ item: BatchItem) -> Double? {
        item.faces.compactMap { face -> Double? in
            guard let ear = face.ear, !earImmune(face) else { return nil }
            return ear
        }.min()
    }

    /// 闭眼是合影小脸在原图上判出来的（earFullRes 的脸判了闭眼）：VLM 复审从 1024 的预览图裁脸，这种脸
    /// 在预览上只有二三十像素宽，而且 layer2 不裁小于 0.3% 的脸，会退回去裁主脸 —— 主脸睁着眼就把整张
    /// 放了。所以这条闭眼复审撤销不了，也不拿去问。要在 applyThresholds 之后看（faces 的 eyeClosed 是那里重算的）。
    nonisolated static func eyesBeyondAppeal(_ item: BatchItem) -> Bool {
        item.faces.contains { $0.earFullRes == true && $0.eyeClosed == true }
    }

    /// 写给 layer2 复审的罪名：合影小脸在原图上判的闭眼不问（问了也是看错脸），别的罪名照问。
    nonisolated static func appealCharges(_ item: BatchItem) -> [String] {
        guard eyesBeyondAppeal(item) else { return item.rejectReasons }
        return item.rejectReasons.filter { $0 != "闭眼" }
    }

    // 整体欠曝 / 过曝：固定常数，不做滑杆。判断看脸，不看整张 —— 低调人像整张很暗、脸是正常的
    // （DSCF7221：整张亮度中位数 47，脸 167）。但只看脸又会冤枉深肤色 / 背光里的正常片，所以欠曝还要
    // 整张「没有一处是亮的」（p99 低）：闪光灯没闪那种是脸和整张一起黑。实测（photot 21 张；DSCF7207 / 7225
    // 按线性光压暗）：脸 正常 134–180、-2EV 86–88、-3EV 61–62；整张 p99 正常 211–229、-2EV 116–120、
    // -3EV 83–86。-2EV 及以内不判，-3EV 起判。
    static let underexposedFaceLuma = 80.0
    static let underexposedFrameP99 = 100.0
    /// 没有脸时看整张中位数，线低得多 —— 没有脸，亮暗多半是画面内容不是曝光：正常亮度的桥景原片 152、
    /// -2EV 79、-4EV 38；本来就暗的屋檐原片 44、-1EV 29（p99 115，靠 p99 那条放过）。
    static let underexposedFrameLuma = 40.0
    /// 脸的亮度中位数到这里皮肤就没层次了（+1EV 216–221、+1.5EV 239–243、+2EV 251–252）。只看有脸的：
    /// 白色无缝背景的静物整张本来就在 245 上下，按整张判会误杀。
    static let overexposedFaceLuma = 240.0

    /// 「欠曝」/「过曝」/ nil。老版本分析的没有亮度数据，不判。
    static func toneReason(_ item: BatchItem) -> String? {
        guard let p99 = item.frameLumaP99 else { return nil }
        if let face = item.faceLuma {
            if face >= overexposedFaceLuma { return "过曝" }
            return face < underexposedFaceLuma && p99 < underexposedFrameP99 ? "欠曝" : nil
        }
        guard let frame = item.frameLuma else { return nil }
        return frame < underexposedFrameLuma && p99 < underexposedFrameP99 ? "欠曝" : nil
    }

    /// 景别 compensation for photos with no burst siblings: the slider value is
    /// the threshold for a close-up (face ≥10% of frame); it relaxes linearly to
    /// 4/9 of that for a tiny face in a wide shot (0.45→0.2 in preset terms) —
    /// Apple's quality score naturally runs lower on small faces, and a wide
    /// environmental portrait shouldn't be graded like a headshot.
    static func compensatedQualityThreshold(slider: Double, faceAreaPct: Double?) -> Double {
        guard let area = faceAreaPct else { return slider }  // legacy data: old behavior
        let tiny = 0.005, closeUp = 0.10
        let fraction = min(1.0, max(0.0, (area - tiny) / (closeUp - tiny)))
        let floor = slider * (0.2 / 0.45)
        return floor + (slider - floor) * fraction
    }

    private static func eyeVerdict(ear: Double, groupBest: Double?, groupEarCount: Int) -> Bool {
        if ear < earAbsoluteFloor { return true }
        if ear >= earOpenGuard { return false }
        if groupEarCount >= 2, let best = groupBest, best > 0 {
            return ear < best * earRelativeFactor
        }
        return ear < earSingleThreshold
    }

    /// 组/场内排名：先看 VLM 表情分，再看 Apple 的 FaceCaptureQuality（它被设计出来
    /// 就是干这个的——给同一个主体的多张抓拍排序），锐度只作最后的抢七 / 无人脸时的
    /// 兜底。近似重复组里明显更糊的（softerInBurst）排在表情分之后、人脸质量之前。返回 nil = 没有候选。
    private static func bestIndex(_ indices: [Int], in items: [BatchItem]) -> Int? {
        let soft = softerInBurst(indices, in: items)
        return indices.max { rankKey(items, $0, soft: soft.contains($0)) < rankKey(items, $1, soft: soft.contains($1)) }
    }

    /// 不带锐度门的那一半。挑「最好那张」、排名次的地方都不直接用它，用 rankKey（多一道近似重复组里的锐度门，要看同组的
    /// 候选，一张照片自己算不出来）：场内自动提名、去重、缩略图上的 #1 #2 #3、「按评分」排序（全局、堆栈、连拍挑选）、
    /// 「这组全留」的兜底、MCP 近似重复组的名次、章节代表照片、精华 Top N。
    /// 这几处用的不是同一个排序的话，标着 #1 的那张不是精选，用户会怀疑软件。
    static func scoreKey(_ item: BatchItem) -> (Int, Double, Double) {
        (item.expressionScore ?? -1, item.faceQuality ?? -1, item.sharpness)
    }

    /// 「按评分」排一批照片（一场、一个近似重复组、跨场多选的几张）：没淘汰的在前，按 rankKey 排 —— 锐度门的参照只在这批
    /// 没淘汰的里找，和 takeStat 的 #1 #2 #3 是同一批候选、同一把尺子，所以没有人工改判时拿精选的那张（去重留下的那张）
    /// 排第一；淘汰的排在后面（它们之间不过门，照 scoreKey）—— 不然闭了眼、人脸质量又最高的那张会排在精选前面。同分按 id。
    /// 堆栈「场内按评分」、连拍挑选、「这组全留」的兜底、MCP 近似重复组的名次、精华 Top N 都走它。人工改的精选不往前挪
    /// （名次是算法的看法）。
    static func scoreOrder(_ members: [BatchItem]) -> [BatchItem] {
        let alive = members.indices.filter { members[$0].verdict != .reject }
        let soft = softerInBurst(alive, in: members)
        let keys = members.indices.map { rankKey(members[$0], soft: soft.contains($0)) }
        let order = members.indices.sorted { a, b in
            let aliveA = members[a].verdict != .reject, aliveB = members[b].verdict != .reject
            if aliveA != aliveB { return aliveA }
            return keys[a] == keys[b] ? members[a].id < members[b].id : keys[a] > keys[b]
        }
        return order.map { members[$0] }
    }

    /// scoreKey 加上锐度门：`soft` = 这张在候选里比自己近似重复组里最清楚的那张糊一截（softerInBurst）。
    /// 门排在表情分后面：VLM 看过、说这张表情更好的，不因为锐度差几个百分点被压下去（复核员的意见）；没有表情分时
    /// （平常都没有）就是「先剔掉糊一截的，剩下的照旧按人脸质量 → 锐度」。
    static func rankKey(_ item: BatchItem, soft: Bool) -> (Int, Int, Double, Double) {
        (item.expressionScore ?? -1, soft ? 0 : 1, item.faceQuality ?? -1, item.sharpness)
    }

    /// = rankKey(items[idx], soft:)，按下标就地读：比较里传 items[idx] 整张会拷一份 BatchItem，n log n 次（提名、场内名次，PI-04）。
    @inline(__always) static func rankKey(_ items: [BatchItem], _ idx: Int, soft: Bool) -> (Int, Int, Double, Double) {
        (items[idx].expressionScore ?? -1, soft ? 0 : 1, items[idx].faceQuality ?? -1, items[idx].sharpness)
    }

    /// 近似重复组里比最清楚的那张低这么多（比例）就算「糊一截」，挑精选、「只留最佳」时排到后面（优化分析 2026-11-18 VQ-03）。
    /// 人脸质量几乎从不相等，锐度以前只管抢七：一组连拍里对焦飘了一下的那张，只要人脸质量高一点就拿精选，开了去重还把
    /// 清楚的那张扔进废片。数（眼眉带，photot 拷贝 + 8 组合成三连拍）：同一组里真片的自然差最多 3.7%（7211 / 7212），
    /// 只平移 0.5% 的 ≤ 0.8%；整张 σ2（4000 万像素上）的那帧低 9.5–12.6%、只糊眼眉 σ3 的低 17–22%，都抓得到；
    /// σ1.5 低 5.9–7.7%（肉眼几乎看不出）有意放过。分析员原来提的 4% 贴着真片的自然差，复核员建议放到 8% 左右。
    static let burstSoftMargin = 0.08

    /// `indices` 里哪几张「比自己近似重复组里最清楚的那张低 burstSoftMargin 以上」。只在同一个 burstGroup（2 秒内、
    /// 构图几乎一样，量的区域一样大，绝对数可比）、同一种锐度口径（sharpness_scope：眼眉带和整张的数没法比）里比，
    /// 不跨组、不跨场 —— 换个姿势锐度能差 25%。最清楚的那张只在 `indices` 里找：闭了眼被判废的、人工改判过的不算对手，
    /// 候选里每组总有一张不糊（最清楚的那张自己）。
    static func softerInBurst(_ indices: [Int], in items: [BatchItem]) -> Set<Int> {
        guard indices.count >= 2 else { return [] }
        struct Key: Hashable {
            let group: Int
            let scope: String?
        }
        var sharpest: [Key: Double] = [:]
        for idx in indices {
            let key = Key(group: items[idx].burstGroup, scope: items[idx].sharpnessScope)
            sharpest[key] = max(sharpest[key] ?? 0, items[idx].sharpness)
        }
        guard sharpest.count < indices.count else { return [] }  // 每组只有一张：没得比
        var soft = Set<Int>()
        for idx in indices {
            let key = Key(group: items[idx].burstGroup, scope: items[idx].sharpnessScope)
            if let best = sharpest[key], items[idx].sharpness < best * (1 - burstSoftMargin) { soft.insert(idx) }
        }
        return soft
    }

    func applyThresholds() {
        // Everything below works on a LOCAL copy and assigns `items` once at the
        // end. Writing `items[i].x = ...` on the @Published array fired one
        // objectWillChange per write — five per photo, ~15k per slider tick on
        // a 3000-photo shoot — which is what made the sliders feel sticky.
        var updated = items
        // 下面整场循环里每张都要读的几样先取成局部的：每读一次 @Published 都要过一遍包装
        // （同名遮住属性，下面一个字不用改；优化分析 2026-11-18 PI-04）。
        let overrides = self.overrides
        let focusThreshold = self.focusThreshold
        let exposureThreshold = self.exposureThreshold
        let faceQualityThreshold = self.faceQualityThreshold

        // Pass 1: per-burst-group baselines (best EAR, best face quality).
        var baselines = GroupBaselines()
        for item in updated {
            if let ear = Self.effectiveEar(item) {
                baselines.bestEar[item.burstGroup] = max(baselines.bestEar[item.burstGroup] ?? 0, ear)
                baselines.earCount[item.burstGroup, default: 0] += 1
            }
            if let q = item.faceQuality {
                baselines.bestQ[item.burstGroup] = max(baselines.bestQ[item.burstGroup] ?? 0, q)
                baselines.qCount[item.burstGroup, default: 0] += 1
            }
        }

        let lines = Lines(focus: focusThreshold, exposure: exposureThreshold, faceQuality: faceQualityThreshold)
        for i in updated.indices {
            let override = overrides[updated[i].id]
            Self.judge(&updated[i], baselines: baselines, lines: lines, override: override)
        }

        // 两趟，作用在两个不同的层上 —— 别合并回一趟：
        //   A. 去重挂在**近似重复**(burstGroup) 上：只有"几乎同一张"才敢自动扔。
        //   B. 精选提名挂在**场**(take) 上：一场 10 张出 1 张最佳，才是摄影师说的
        //      "这条里这张最好"。以前提名也挂在 burstGroup 上，于是 10 张的场里
        //      会冒出 2 张精选（各自赢下自己那对近似重复），既不直观也没用。
        // 顺序不能反：先去重，被扔掉的重复张就不该再参与本场的最佳评选。

        // A. 近似重复去重。分组本来只用来"提名"，组内其余照片原封不动留在可用里
        // ——一组全清晰全睁眼时等于什么都没做。开关打开后，没赢下这一组、又没被
        // 人工改判过的，带着「连拍重复」进废片，和闭眼/虚焦一样能用理由 chip 回查。
        // 人工改判过的一律不碰（手判永远压过规则）。
        if rejectBurstDuplicates {
            var dupGroups: [Int: [Int]] = [:]
            for (idx, item) in updated.enumerated() where item.verdict != .reject {
                dupGroups[item.burstGroup, default: []].append(idx)
            }
            for (_, indices) in dupGroups { dedupe(indices, in: &updated) }
        }

        // B. 精选提名，按「场」，且只在还剩 2 张以上存活时 —— 精选必须是赢过真实
        // 对手来的，不能只是没人跟它抢。
        var takeGroups: [Int: [Int]] = [:]
        for (idx, item) in updated.enumerated() where item.verdict != .reject {
            takeGroups[item.take, default: []].append(idx)
        }
        for (_, indices) in takeGroups { nominate(indices, in: &updated) }

        items = updated
        rebuildDerived(baselines: baselines)
    }

    /// 三根滑杆的线（对焦下限、曝光裁切上限、人脸质量下限）。
    struct Lines: Equatable {
        var focus: Double
        var exposure: Double
        var faceQuality: Double
    }

    /// 一张照片里三条线要看的那几个数（lineCharges、isBorderline 只看这些）。
    struct LineInput {
        var focus: Double
        var clip: Double
        var faceQuality: Double?
        var faceAreaPct: Double?
        var group: Int

        init(_ item: BatchItem) {
            focus = BatchStore.focusValue(item)
            clip = item.worstClipPct
            faceQuality = item.faceQuality
            faceAreaPct = item.faceAreaPct
            group = item.burstGroup
        }

        /// 整场扫的时候按下标就地读：把 items[idx] 整张传进函数会拷一份 BatchItem（二十来个引用计数一加一减），
        /// 7980 张一格问三遍就是 28 百万条指令。读的和上面那个一样（focusValue 那一句照抄）。
        @inline(__always) init(_ items: [BatchItem], _ idx: Int) {
            focus = items[idx].focus ?? BatchStore.legacyFocus(fromSharpness: items[idx].sharpness)
            clip = items[idx].worstClipPct
            faceQuality = items[idx].faceQuality
            faceAreaPct = items[idx].faceAreaPct
            group = items[idx].burstGroup
        }
    }

    /// 一张照片的理由里看线的只有这三样：虚焦、曝光裁切、人脸质量低（judge 加理由用它；拖滑杆的快路径拿新旧两组线各问一遍，
    /// 三样都一样的照片这一下判决、理由什么都不会变 —— 两边是同一个判断，不会一边按区间算、一边按比较算对不上）。
    private static func lineCharges(_ input: LineInput, baselines: GroupBaselines,
                                    lines: Lines) -> (blur: Bool, clip: Bool, quality: Bool) {
        var quality = false
        if lines.faceQuality > 0, let q = input.faceQuality {
            if (baselines.qCount[input.group] ?? 0) >= 2, let best = baselines.bestQ[input.group] {
                // Burst siblings exist: only a clear intra-group loser is suspect.
                quality = q < best - Self.qualityGroupGap
            } else {
                quality = q < Self.compensatedQualityThreshold(slider: lines.faceQuality, faceAreaPct: input.faceAreaPct)
            }
        }
        return (input.focus < lines.focus, input.clip >= lines.exposure, quality)
    }

    /// 一张照片自己的那一段判决：闭眼（组内相对）、理由、复审平反、判决（人工改判 > 有理由就废）。去重、提名要看同组 / 同场的
    /// 别的照片，不在这里。整场重算（applyThresholds）每张都过它，拖滑杆的快路径（applyThresholdChange）只让翻过线的过它。
    private static func judge(_ item: inout BatchItem, baselines: GroupBaselines, lines: Lines, override: Verdict?) {
        let group = item.burstGroup
        let earCount = baselines.earCount[group] ?? 0

        // Dynamic eye state: photo-level for the verdict, then the same rule
        // per face so the strip badges tell the same story.
        let eyeClosed: Bool?
        if let ear = Self.effectiveEar(item) {
            eyeClosed = Self.eyeVerdict(ear: ear, groupBest: baselines.bestEar[group],
                                        groupEarCount: earCount)
        } else if item.faces.contains(where: { $0.ear != nil }) {
            eyeClosed = nil  // faces exist but all EAR-immune (too small)
        } else {
            eyeClosed = item.eyeClosed  // legacy session without raw EARs
        }
        item.dynamicEyeClosed = eyeClosed
        for f in item.faces.indices {
            let face = item.faces[f]
            guard let ear = face.ear else { continue }
            let closed: Bool?
            if Self.earImmune(face) {
                closed = nil
            } else {
                closed = Self.eyeVerdict(ear: ear, groupBest: baselines.bestEar[group],
                                         groupEarCount: earCount)
            }
            if closed != face.eyeClosed {
                item.faces[f] = FaceInfo(bbox: face.bbox, eyeClosed: closed, ear: face.ear,
                                         areaPct: face.areaPct, earFullRes: face.earFullRes)
            }
        }

        let charges = lineCharges(LineInput(item), baselines: baselines, lines: lines)
        var reasons: [String] = []
        if item.fileCorrupt { reasons.append("文件损坏") }
        if eyeClosed == true { reasons.append("闭眼") }
        if charges.blur { reasons.append("虚焦") }
        if charges.clip { reasons.append("曝光裁切") }
        if let tone = Self.toneReason(item) { reasons.append(tone) }
        if charges.quality { reasons.append("人脸质量低") }
        if item.vlmReject { reasons.append("VLM建议淘汰") }

        // Appeal court: the VLM can only clear the SPECIFIC charge it
        // re-examined; a photo walks when no charges remain. Verdicts stay
        // valid across slider moves — "the subject IS sharp" doesn't depend
        // on where the threshold sits.
        var rescued: [String] = []
        func clear(_ charge: String, when verdict: Bool?) {
            guard verdict == true, reasons.contains(charge) else { return }
            reasons.removeAll { $0 == charge }
            rescued.append(charge)
        }
        if !Self.eyesBeyondAppeal(item) {
            clear("闭眼", when: item.appealClosedEyes.map { !$0 })
        }
        clear("虚焦", when: item.appealSubjectSharp)
        clear("曝光裁切", when: item.appealIntentionalExposure)
        // 欠曝 / 过曝问的是同一个问题（是不是刻意的低调 / 高调、剪影），答案一并清。
        clear("欠曝", when: item.appealIntentionalExposure)
        clear("过曝", when: item.appealIntentionalExposure)
        item.vlmRescued = rescued
        item.rejectReasons = reasons

        // Manual override wins over every threshold: a manual non-reject keeps
        // the photo alive no matter what the sliders say, and vice versa.
        let auto: Verdict = reasons.isEmpty ? .usable : .reject
        item.verdict = override ?? auto
    }

    /// 一个近似重复组的去重。`indices` = 组里还没被淘汰的（items 顺序）。
    private func dedupe(_ indices: [Int], in updated: inout [BatchItem]) {
        guard indices.count >= 2 else { return }
        let overrides = self.overrides  // 组里每张都读（同名遮住属性，下面一个字不用改；优化分析 2026-11-18 PI-04）
        // 组里有人工精选就以它为准，不另外自动挑一张。
        let manualPicks = indices.filter { overrides[updated[$0].id] == .pick }
        var winners = Set(manualPicks)
        if manualPicks.isEmpty,
           let best = Self.bestIndex(indices.filter { overrides[updated[$0].id] == nil }, in: updated) {
            winners.insert(best)
        }
        let twins = Self.splitTwinRaws(indices, in: updated)
        for idx in indices where !winners.contains(idx) && overrides[updated[idx].id] == nil {
            // RAW、JPG 分卡存 / 分文件夹放时同一帧成了两张（审查 M01）：组里有它那张 JPG 时 RAW 不算「连拍重复」，
            // 不然「移到废纸篓」会把这一帧唯一的 RAW 挪走。只护 RAW，那张 JPG 照常去重。
            if twins.contains(idx) { continue }
            updated[idx].rejectReasons.append("连拍重复")
            updated[idx].verdict = .reject
        }
    }

    /// 一场的精选提名。`indices` = 这一场还没被淘汰的（items 顺序）。
    private func nominate(_ indices: [Int], in updated: inout [BatchItem]) {
        guard indices.count >= 2 else { return }
        let overrides = self.overrides  // 场里每张都读（同名遮住属性，下面一个字不用改；优化分析 2026-11-18 PI-04）
        // 按「帧」数对手：分卡存 / 分文件夹放的同一帧（RAW 和它那张 JPG，审查 M01）只算一张 —— 去重护住 RAW 以后，
        // 单帧的场里剩下这一对，不该提出一张没有真实对手的精选。只用来数，候选还是这一场全部存活的照片。
        // （查表，不逐对比：一场几百上千张时逐对比是 n²，见 splitTwinRaws。）
        let twins = Self.splitTwinRaws(indices, in: updated)
        guard indices.count - twins.count >= 2 else { return }
        // 场里有人工精选就让给它，不在旁边再自动挑一张。
        if indices.contains(where: { overrides[updated[$0].id] == .pick }) { return }
        if let best = Self.bestIndex(indices.filter { overrides[updated[$0].id] == nil }, in: updated) {
            updated[best].verdict = .pick
        }
    }

    // MARK: - 改判的局部重算

    /// 无头运行（自检、冒烟、门禁）时每次局部重算（改判、拖阈值滑杆两条都算）完再整场重算一遍对账，对不上就退出
    /// （--perf 量手感时关掉）。
    static var verifyOverrideFastPath = AppRuntime.headless
    /// 局部重算走了几回（自检看它确实走到了）。
    private(set) var overrideFastPathRuns = 0

    /// 只有人工改判变了（overrides / acceptedIDs / aiOverrides）时的重算。以前改一张也整场重算（8000 张约 90 ms）。
    /// 一张照片的理由（闭眼、虚焦…）只看它自己和线，和改判无关；改判能牵动的只有两样：它那个近似重复组谁被去重、
    /// 它那一场（和被去重牵到的场）提名谁。所以只重算这几组、这几场，其余照片原样不动；derived 里按场的小计换掉这几场的。
    /// derived 不是照现在这份 items 和线算的（derivedStamp 对不上）就老老实实整场重算。
    private func applyOverrideChange(_ ids: some Collection<String>) {
        guard derivedStamp == currentStamp, derived.indexByID.count == items.count else {
            applyThresholds()
            return
        }
        var d = derived
        var updated = items
        var seeds: [Int] = []
        for id in ids {
            guard let idx = d.indexByID[id], updated.indices.contains(idx), updated[idx].id == id else { continue }
            seeds.append(idx)
        }
        let chapters = recomputeAround(seeds, in: &updated, &d)
        items = updated
        finishDerived(&d, chapters: chapters)
        derived = d
        derivedStamp = currentStamp
        overrideFastPathRuns += 1

        if Self.verifyOverrideFastPath {
            let fastItems = items, fast = derived
            applyThresholds()
            if let diff = Self.fastPathDiff(fastItems, fast, items, derived) {
                FileHandle.standardError.write("改判局部重算和整场重算对不上：\(diff)\n".data(using: .utf8)!)
                exit(70)
            }
        }
    }

    /// 改判、拖滑杆两条局部重算共用的一段：`seeds`（items 下标）这几张的判决前提变了（人工改判了，或者理由刚按新的线重判过）。
    /// 它们所在的近似重复组重新去重，牵到的场重新提名、换掉这几场的小计（derived 里按场的那份）。返回牵到的章节（finishDerived
    /// 只重算这几段）。调用前 seeds 的 rejectReasons 要是新的 —— 去重贴的「连拍重复」除外，这里摘掉重贴。
    private func recomputeAround(_ seeds: [Int], in updated: inout [BatchItem], _ d: inout Derived) -> Set<Int> {
        var groups = Set<Int>(), takes = Set<Int>()
        for idx in seeds {
            groups.insert(updated[idx].burstGroup)
            takes.insert(updated[idx].take)
        }
        let overrides = self.overrides  // 每张都读（同名遮住属性，下面一个字不用改）
        // 按下标读（传 updated[idx] 整张进来会拷一份 BatchItem）
        func auto(_ idx: Int) -> Verdict {
            overrides[updated[idx].id] ?? (updated[idx].rejectReasons.isEmpty ? .usable : .reject)
        }
        // 这几个近似重复组：去掉上次去重贴的理由，回到去重之前，再去重一次。
        var inGroups = Set<Int>()
        for group in groups {
            let members = d.burstIndices[group] ?? []
            for idx in members {
                inGroups.insert(idx)
                takes.insert(updated[idx].take)
                if updated[idx].rejectReasons.contains("连拍重复") {
                    updated[idx].rejectReasons.removeAll { $0 == "连拍重复" }
                }
                updated[idx].verdict = auto(idx)
            }
            if rejectBurstDuplicates {
                dedupe(members.filter { updated[$0].verdict != .reject }, in: &updated)
            }
        }
        // 牵到的场：组外的照片去重结果没变（理由还在），只把上次提名的精选放回去，再提名一次。
        for take in takes {
            guard let slot = d.takeSlot[take] else { continue }
            let members = d.takeRows[slot].indices.sorted()
            for idx in members where !inGroups.contains(idx) { updated[idx].verdict = auto(idx) }
            nominate(members.filter { updated[$0].verdict != .reject }, in: &updated)
            if let old = d.takeStats[take] { Self.fold(old, into: &d, sign: -1) }
            let stat = takeStat(members, in: updated)
            d.takeStats[take] = stat
            Self.fold(stat, into: &d, sign: 1)
        }
        return Set(takes.compactMap { d.takeChapter[$0] })
    }

    // MARK: - 拖阈值滑杆的局部重算（优化分析 2026-11-18 PI-04）

    /// 拖阈值滑杆走了几回快路径、最近一回重判了几张（自检看它确实走到了，BatchPerf 打出来）。
    private(set) var thresholdFastPathRuns = 0
    private(set) var thresholdFastPathRejudged = 0
    /// 翻过线的照片超过这个比例就整场重算（牵到的场多了，局部重算不比整场省）。只是省不省的取舍，不关对错：阈值滑杆的自检
    /// 有一半拖法把它拉到 1，大跳、人脸质量过零也走快路径，照样要和整场重算对得上。
    static var thresholdFastPathMaxShare = 0.25

    /// 拖阈值滑杆（三根线、预设、「应用」建议，都经 onThresholdEdited）时的重算。以前每一下整场重算：7980 张一格 335 百万条
    /// 指令在这（逐张重判 76、去重提名 70、建索引 / 按场分行 / 每场小计 149、章节 28），网格、右栏重画另算；现在一张没翻的一格
    /// 约 8 百万条，翻一成照片的约 105–110 百万条（--perf thresh 的「其中设属性那一句」）。
    /// 一张照片的理由里只有虚焦、曝光裁切、人脸质量低看线（lineCharges），所以拿 derived 是照哪组线算的（derivedStamp）和
    /// 现在的线各问一遍：三样都一样的照片这一下什么都不变；变了的重判（judge），再照改判那样只重算它们牵到的组、场、章节
    /// （recomputeAround）。索引、按场分好的行、直方图、组基线都和线无关，原样留着；临界张数看线，整场数一遍（便宜）。
    /// derived 不是照现在这份 items 算的（derivedStamp 除了三条线还有别的对不上）、或者翻过线的超过四分之一（预设一下跳好几档、
    /// 人脸质量从「关闭」拨开；thresholdFastPathMaxShare）就整场重算。
    private func applyThresholdChange() {
        let lines = Lines(focus: focusThreshold, exposure: exposureThreshold, faceQuality: faceQualityThreshold)
        let old = Lines(focus: derivedStamp.focus, exposure: derivedStamp.exposure, faceQuality: derivedStamp.faceQuality)
        var expected = derivedStamp
        expected.focus = lines.focus
        expected.exposure = lines.exposure
        expected.faceQuality = lines.faceQuality
        guard expected == currentStamp, derived.indexByID.count == items.count else {
            applyThresholds()
            return
        }
        var d = derived
        let baselines = d.baselines
        let current = items  // 整场扫：拿一份本地的，按下标就地读
        var flipped: [Int] = []
        var borderline = 0
        for idx in current.indices {
            let input = LineInput(current, idx)
            if Self.lineCharges(input, baselines: baselines, lines: old) != Self.lineCharges(input, baselines: baselines, lines: lines) {
                flipped.append(idx)
            }
            if Self.isBorderline(input, lines: lines) { borderline += 1 }
        }
        guard Double(flipped.count) <= Double(current.count) * Self.thresholdFastPathMaxShare else {
            applyThresholds()
            return
        }
        d.borderlineCount = borderline
        var chapters = Set<Int>()
        if !flipped.isEmpty {
            var updated = current
            let overrides = self.overrides
            for idx in flipped {
                let override = overrides[updated[idx].id]
                Self.judge(&updated[idx], baselines: baselines, lines: lines, override: override)
            }
            chapters = recomputeAround(flipped, in: &updated, &d)
            items = updated
        }
        // 一张都没翻：items 原样不动（不发布），只有临界张数、阈值建议这些看线的跟着变。
        finishDerived(&d, chapters: chapters)
        derived = d
        derivedStamp = currentStamp
        thresholdFastPathRuns += 1
        thresholdFastPathRejudged = flipped.count

        if Self.verifyOverrideFastPath {
            let fastItems = items, fast = derived
            applyThresholds()
            if let diff = Self.fastPathDiff(fastItems, fast, items, derived) {
                FileHandle.standardError.write("拖阈值滑杆的局部重算和整场重算对不上：\(diff)\n".data(using: .utf8)!)
                exit(70)
            }
        }
    }

    /// 局部重算（a / da）和整场重算（b / db）哪里不一样（nil = 逐字段相同）：items 整张比，derived 每一样都比。
    /// 不是 private：拖阈值滑杆的自检（ThresholdFastPathSelfTest）也拿它比。
    static func fastPathDiff(_ a: [BatchItem], _ da: Derived, _ b: [BatchItem], _ db: Derived) -> String? {
        guard a.count == b.count else { return "张数 \(a.count) / \(b.count)" }
        for i in a.indices where a[i].verdict != b[i].verdict || a[i].rejectReasons != b[i].rejectReasons {
            return "\(a[i].id)：\(a[i].verdict.rawValue) \(a[i].rejectReasons) / \(b[i].verdict.rawValue) \(b[i].rejectReasons)"
        }
        for i in a.indices where a[i] != b[i] {
            return "\(a[i].id) 判决、理由一样，别的字段不一样（平反 \(a[i].vlmRescued) / \(b[i].vlmRescued)、"
                + "闭眼 \(String(describing: a[i].dynamicEyeClosed)) / \(String(describing: b[i].dynamicEyeClosed))…）"
        }
        return derivedDiff(da, db)
    }

    /// Derived 的每一样（加了字段这里也要加一行）。一句一样：拼成一长串 || 在 CI 的 Swift 6.1 上类型检查慢。
    private static func derivedDiff(_ da: Derived, _ db: Derived) -> String? {
        if da.verdictCounts != db.verdictCounts { return "verdictCounts \(da.verdictCounts) / \(db.verdictCounts)" }
        if da.reasonCounts != db.reasonCounts { return "reasonCounts \(da.reasonCounts) / \(db.reasonCounts)" }
        if da.chapterSegments != db.chapterSegments { return "chapterSegments" }
        if da.chapterWarnings != db.chapterWarnings { return "chapterWarnings" }
        if da.borderlineCount != db.borderlineCount { return "borderline \(da.borderlineCount) / \(db.borderlineCount)" }
        if da.pendingTakeCount != db.pendingTakeCount { return "pendingTakeCount" }
        if da.pendingTakes != db.pendingTakes { return "pendingTakes" }
        if da.takeRank != db.takeRank { return "takeRank" }
        if da.thresholdSuggestions != db.thresholdSuggestions { return "thresholdSuggestions" }
        if da.takeRows.map(\.take) != db.takeRows.map(\.take) { return "takeRows（场）" }
        if da.takeRows.map(\.indices) != db.takeRows.map(\.indices) { return "takeRows（成员）" }
        if da.recommendationSummary != db.recommendationSummary { return "recommendationSummary" }
        if da.byVerdict != db.byVerdict { return "byVerdict" }
        if da.focusBins != db.focusBins { return "focusBins" }
        if da.exposureBins != db.exposureBins { return "exposureBins" }
        if da.faceQualityBins != db.faceQualityBins { return "faceQualityBins" }
        if da.autoRejectCount != db.autoRejectCount { return "autoRejectCount" }
        if da.manualOverrideCount != db.manualOverrideCount { return "manualOverrideCount" }
        if da.aiOverrideCount != db.aiOverrideCount { return "aiOverrideCount" }
        if da.xmpStaleCount != db.xmpStaleCount { return "xmpStale" }
        if da.clientPickCount != db.clientPickCount { return "clientPickCount" }
        if da.clientPickRejectCount != db.clientPickRejectCount { return "clientPickRejectCount" }
        if da.faceQualityAbsoluteValues != db.faceQualityAbsoluteValues { return "faceQualityAbsoluteValues" }
        if da.indexByID != db.indexByID { return "indexByID" }
        if da.takeStats != db.takeStats { return "takeStats" }
        if da.takeSlot != db.takeSlot { return "takeSlot" }
        if da.burstIndices != db.burstIndices { return "burstIndices" }
        if da.takeChapter != db.takeChapter { return "takeChapter" }
        if da.chapterMembers != db.chapterMembers { return "chapterMembers" }
        if da.baselines != db.baselines { return "baselines" }
        return nil
    }

    // MARK: - 接受全部推荐（Aftershoot 的一键过）

    /// 还没定的场里，会被「接受全部推荐」动到的：场数 / 会变废片的张数。
    /// 住 Derived：顶栏按钮的 disabled 和确认框标题都读它，每次重绘对 3000 张
    /// 重新分组就是刚从 groupedItems 里清掉的那个坑。
    var recommendationSummary: (takes: Int, rejects: Int) { derived.recommendationSummary }

    /// 每个有精选的待处理场：精选留下（钉成精选，否则砍完对手它会掉回可用），
    /// 其余**没被人工改判**的可用设为废片。人工标过可用的一律不碰 —— 那是用户
    /// 亲手做的决定。写进去的都记在 acceptedIDs：判决钉住了，但不算「人工改判」。
    /// 整个操作一条撤销记录，⌘Z 一次全部回来。
    /// chapter 非 nil = 只动这一章（时间轴「只看这一章」开着时的「本章接受推荐」）。
    ///
    /// AI 出处（aiOverrides）和分组行的「接受推荐」（applyOverrides(recommendedDecision, accepted: true)）归属不一样，是有意的：
    /// 分组行把这一场每一张都写一遍，AI 放行成精选、这次判决没变的那张也在里面 —— 用户看着这一场点了确认，就算用户的
    /// （拿掉 AI 标记，之后进阈值建议、changed_by 是 user，和亲手按一下同一个判决一样）。这里只写要变的（本来就钉成精选的
    /// 不写），没写到的照片用户没在这一步碰过，AI 标记留着、照旧算 AI 的。产品规则：用户在这一场上确认过 = 用户的。
    @discardableResult
    func acceptAllRecommendations(inChapter chapter: Int? = nil) -> Int {
        var changes: [(id: String, verdict: Verdict)] = []
        var takes = 0
        let scope = chapter.map { c in items.filter { Self.timelineChapter(of: $0) == c } } ?? items
        for (_, members) in Dictionary(grouping: scope, by: \.take) {
            let picks = members.filter { $0.verdict == .pick }
            guard !picks.isEmpty else { continue }
            let losers = members.filter { $0.verdict == .usable && overrides[$0.id] == nil }
            guard !losers.isEmpty else { continue }
            takes += 1
            for p in picks where overrides[p.id] != .pick { changes.append((p.id, .pick)) }
            for l in losers { changes.append((l.id, .reject)) }
        }
        guard !changes.isEmpty else { return 0 }
        pushUndo(changes.map(\.id))
        for c in changes {
            overrides[c.id] = c.verdict
            acceptedIDs.insert(c.id)
        }
        dropAIMarks(changes.map(\.id))
        saveOverrides()
        applyThresholds()
        return takes
    }

    /// 某一章里「接受推荐」会动到的：场数 / 会变废片的张数（和 Derived 里全场那份同一个算法）。
    /// 只在「只看这一章」开着时算，不进 Derived。
    func recommendationSummary(inChapter chapter: Int) -> (takes: Int, rejects: Int) {
        var alive: [Int: [BatchItem]] = [:]
        for item in items where item.verdict != .reject && Self.timelineChapter(of: item) == chapter {
            alive[item.take, default: []].append(item)
        }
        var takes = 0, rejects = 0
        for (_, members) in alive where members.contains(where: { $0.verdict == .pick }) {
            let losers = members.filter { $0.verdict == .usable && overrides[$0.id] == nil }.count
            if losers > 0 { takes += 1; rejects += losers }
        }
        return (takes, rejects)
    }

    // MARK: - 精华 Top N (Aftershoot 的 Sneak Peek)

    /// 全场评分最高的 N 张：精选优先，不够再从可用里按评分补。`fromUsable` 是补了
    /// 几张 —— 界面上要说清楚，别让人以为精华全是精选。
    func topPicks(_ n: Int) -> (ids: [String], fromUsable: Int) {
        // 精选、可用一起按 scoreOrder 排（锐度门的参照在全部没淘汰的里找，和场内名次一样），再按判决分开取：从可用里补时，
        // 近似重复组里糊一截的排在后面。
        let ranked = Self.scoreOrder(items.filter { $0.verdict != .reject })
        let picks = ranked.filter { $0.verdict == .pick }
        if picks.count >= n { return (picks.prefix(n).map(\.id), 0) }
        let fill = ranked.filter { $0.verdict == .usable }.prefix(n - picks.count)
        return (picks.map(\.id) + fill.map(\.id), fill.count)
    }

    // MARK: - 阈值建议（从你的改判反推，不是机器学习）

    /// 只做三个有滑杆的理由。闭眼是组内相对 EAR、VLM 没有滑杆 —— 那两个不编建议。
    struct ThresholdSuggestion: Identifiable, Equatable {
        enum Kind: String { case focus = "对焦下限", exposure = "曝光裁切上限", faceQuality = "人脸质量下限" }
        let kind: Kind
        /// 被这条线判死、又被你放行的张数（放行 = 有人工改判且不是废片）。
        let released: Int
        /// 建议的那条线能救回其中几张。不追求全救：一张硬留的纪念照会把线拖到地板。
        let rescued: Int
        let current: Double
        let suggested: Double
        var id: String { kind.rawValue }
        var currentText: String { Self.format(kind, current) }
        var suggestedText: String { Self.format(kind, suggested) }
        static func format(_ kind: Kind, _ v: Double) -> String {
            switch kind {
            case .focus: return String(format: "%.0f", v)
            case .exposure: return String(format: "%.1f%%", v * 100)
            case .faceQuality: return String(format: "%.2f", v)
            }
        }
    }

    /// 至少 3 张样本才开口。建议值 = 能救回 ≥75% 放行张的那条线（再退一格滑杆
    /// 步长），不是"救回全部"—— 第一版用放行里最差的那张，你放行的 4 张虚焦里
    /// 有一张对焦 20 的纪念照，建议就变成"降到 15"，按这个拧全场虚焦全放进来。
    /// AI 经实时桥放行的（aiOverrides）也不算：那是模型的判断，不是你在纠正滑杆。
    private func computeThresholdSuggestions() -> [ThresholdSuggestion] {
        // 整场只扫一遍、就地读（每次改判都会走到这）：先挑出「带着理由、又被你亲手放行」的那几张，再按理由分。
        let items = self.items
        // 每张带理由的都读：先取成局部的（同名遮住属性，下面一个字不用改；优化分析 2026-11-18 PI-04）。
        let overrides = self.overrides, acceptedIDs = self.acceptedIDs
        var freed: [BatchItem] = []
        for idx in items.indices where !items[idx].rejectReasons.isEmpty {
            let id = items[idx].id
            if overrides[id].map({ $0 != .reject }) == true, !acceptedIDs.contains(id), aiOverrides[id] == nil {
                freed.append(items[idx])
            }
        }
        func released(_ reason: String) -> [BatchItem] {
            freed.filter { $0.rejectReasons.contains(reason) }
        }
        /// 排好序的值里，覆盖 ≥75% 的那个分位点。`lineIsMinimum` = 这条线是下限
        /// （锐度/人脸质量：值 ≥ 线才放行），否则是上限（曝光：值 ≤ 线才放行）。
        func robust(_ values: [Double], lineIsMinimum: Bool) -> Double {
            let sorted = values.sorted()
            let keep = Int((Double(sorted.count) * 0.75).rounded(.up))
            return lineIsMinimum ? sorted[sorted.count - keep] : sorted[keep - 1]
        }
        var out: [ThresholdSuggestion] = []
        let blur = released("虚焦")
        if blur.count >= 3 {
            let values = blur.map(Self.focusValue)
            let suggested = max(0, (robust(values, lineIsMinimum: true) / 5).rounded(.down) * 5 - 5)
            if suggested < focusThreshold {
                out.append(.init(kind: .focus, released: blur.count,
                                 rescued: values.filter { $0 >= suggested }.count,
                                 current: focusThreshold, suggested: suggested))
            }
        }
        let clip = released("曝光裁切")
        if clip.count >= 3 {
            let values = clip.map(\.worstClipPct)
            let suggested = min(0.5, (robust(values, lineIsMinimum: false) * 200).rounded(.up) / 200 + 0.005)
            if suggested > exposureThreshold {
                out.append(.init(kind: .exposure, released: clip.count,
                                 rescued: values.filter { $0 < suggested }.count,
                                 current: exposureThreshold, suggested: suggested))
            }
        }
        if faceQualityThreshold > 0 {
            let face = released("人脸质量低").filter { $0.faceQuality != nil }
            if face.count >= 3 {
                let values = face.compactMap(\.faceQuality)
                let suggested = max(0, ((robust(values, lineIsMinimum: true) - 0.05) * 20).rounded(.down) / 20)
                if suggested < faceQualityThreshold {
                    out.append(.init(kind: .faceQuality, released: face.count,
                                     rescued: values.filter { $0 >= suggested }.count,
                                     current: faceQualityThreshold, suggested: suggested))
                }
            }
        }
        return out
    }

    /// 「应用」：把滑杆拧到建议值。走 didSet → applyThresholds + 保存 + 预设变自定义。
    func applySuggestion(_ s: ThresholdSuggestion) {
        switch s.kind {
        case .focus: focusThreshold = s.suggested
        case .exposure: exposureThreshold = s.suggested
        case .faceQuality: faceQualityThreshold = s.suggested
        }
    }

    /// 你手动废掉、但当前滑杆一个理由都没给的张数 —— 滑杆漏掉的。只报数，不编建议：
    /// 没有信号说明是哪条线该收紧。「接受推荐」废掉的落选张不算：那是算法自己的推荐，不是你在纠错；AI 经实时桥废掉的也不算。
    var manualRejectsWithoutReason: Int {
        items.filter {
            overrides[$0.id] == .reject && $0.rejectReasons.isEmpty && !acceptedIDs.contains($0.id) && aiOverrides[$0.id] == nil
        }.count
    }

    // MARK: - Trash rejects

    /// 移废片时把一个文件放进废纸篓用的动作，nil = FileManager.trashItem。只给自检换掉（不往真的废纸篓里放东西）。
    var trashMover: (@Sendable (URL) throws -> Void)?

    /// Moves every 废片's files to the TRASH (never permanent deletion — a wrong
    /// threshold or a mis-click must always be recoverable from the Finder trash).
    /// A RAW+JPEG pair goes together, along with its .xmp sidecar, and the photo
    /// disappears from the session + persisted artifacts so it doesn't resurface
    /// as a broken entry.
    /// 客户选中的废片不动：客户点名要精修的，判成废片也留着（菜单、确认框上的张数也不算它们）。
    /// 拼图页、印样帧、存好的方案里用到的默认也不动（`includeCollage` = 确认框里的「连这些一起移」，格子会空）。
    func trashRejects(includeCollage: Bool = false) {
        guard !isRunning else {
            lastError = "正在处理中，先点“取消”再移动废片"
            return
        }
        // 存储卡上（审查 S07）：移到的是卡自己的 .Trashes，不是系统废纸篓，格式化卡就找不回来。
        if let why = cardWriteRefusal("废片移到废纸篓只会进卡自己的废纸篓（.Trashes），格式化卡就找不回来，这里不移") {
            lastError = why
            return
        }
        // 真移之前现取一次拼图在用的（拼图工程先挂到这一场）：菜单上的张数是之前推过来的，这期间可能又排了一版。
        refreshCollageInUse()
        // 拼图工程这次没读进来：说不清哪些废片在拼图里用，默认一张都不移（确认框里点「连这些一起移」才移）。
        if !includeCollage, let unknown = collageInUseUnknown {
            lastError = "拼图工程没读进来（\(unknown)），说不清哪些废片用在拼图 / 印样 / 方案里，默认一张都不移" +
                " —— 修好拼图工程后重新打开这一场；确定不要了的话，在确认框里点「连这些一起移」（拼图里用到的格子会空）"
            return
        }
        let rejects = includeCollage ? trashableRejectsIncludingCollage : trashableRejects
        let keptForClient = clientPickRejectCount
        let keptForCollage = includeCollage ? 0 : collageProtectedRejectCount
        let inCollage = includeCollage ? collageInUseIDs : []
        guard !rejects.isEmpty else {
            if keptForCollage > 0 {
                let client = keptForClient > 0 ? "客户选中的 (\(keptForClient) 张) 或" : ""
                lastError = "废片都是" + client + "拼图 / 印样 / 方案里用到的 (\(keptForCollage) 张)，默认不移" +
                    " —— 要连拼图里的一起移，在确认框里点「连这些一起移」"
            } else if keptForClient > 0 {
                lastError = "废片都是客户选中的 (\(keptForClient) 张)，没有要移的"
            }
            return
        }
        // 照片文件夹不在了就别开工：一张也移不动，却会把这些 id 从结果里抹掉。
        if let dir = photoDir, !FileManager.default.fileExists(atPath: dir.path) {
            lastError = "照片文件夹「\(dir.lastPathComponent)」不存在 (被删除、改名或硬盘未挂载)，无法移动废片"
            return
        }
        isRunning = true
        lastError = nil
        // trashItem is a Finder-level operation (~ms each); hundreds of rejects
        // would beachball the UI if done here — file work goes off-main, only
        // the bookkeeping comes back.
        // 旁边的 .xmp 只在共用它的照片（按整场算，不只看要移的）这次全都移走时才带走：同名的另一张还留着（HEIC 废了、
        // JPG 留着），它的星级、LR 调色就在这个文件里。主线程按完整的 items 算好再交给后台。
        let sidecars = SidecarSharing.trashSidecars(moving: rejects.map { ($0.id, $0.rawPath) },
                                                    all: items.map { ($0.id, $0.rawPath) })
        // 老版本分析的、按坏掉的 JPG 判废的 RAW+JPG（自动判的）：RAW 从没看过，不移。亲手改判的照你的。
        let unseenRaw = rejects.filter { $0.judgedFromBrokenPair && !isManual($0.id) }.map(\.id)
        let allJobs = rejects.filter { !unseenRaw.contains($0.id) }.map {
            (id: $0.id, rawPath: $0.rawPath, decodePath: $0.decodePath, brokenPath: $0.brokenPairPath,
             previewPath: $0.previewPath, xmp: sidecars.carry[$0.id]?.xmp, xmpAfter: sidecars.carry[$0.id]?.after ?? [])
        }
        let keptSidecars = sidecars.kept
        let data = sessionDir
        let mover = trashMover
        cancelFlag = AnalysisEngine.CancelFlag()
        let flag = cancelFlag

        Task.detached { [weak self] in
            let fm = FileManager.default
            var trashedIDs: Set<String> = []
            var failed: [String] = []
            // 每张为什么没移成（审查 D03），和「移走了一半」的：RAW 已经进了废纸篓、配对的 JPG / .xmp 抛错。
            var failureReasons: [String: String] = [:]
            var partial: [TrashPartial] = []
            // 动手前逐张核对：同一个路径上换了别的照片（没重新分析）的，旧判决不能作用到新文件上。
            let analyzed = SessionLocation.AnalyzedFiles(sessionDir: data)
            let mismatched = allJobs.filter {
                analyzed.isReplaced(id: $0.id, rawPath: $0.rawPath, decodePath: $0.decodePath, brokenPath: $0.brokenPath)
            }.map(\.id)
            let skip = Set(mismatched)
            let jobs = allJobs.filter { !skip.contains($0.id) }
            let total = jobs.count
            for (index, job) in jobs.enumerated() {
                if flag.isSet { break }
                var urls = [URL(fileURLWithPath: job.rawPath)]
                if job.decodePath != job.rawPath {
                    urls.append(URL(fileURLWithPath: job.decodePath))
                }
                // 坏掉的那张 JPG 也是这一张照片的：按画面判废了就一起走。
                if let broken = job.brokenPath, broken != job.rawPath {
                    urls.append(URL(fileURLWithPath: broken))
                }
                // 共用这个 .xmp 的另几张都移成了才带走它（排在前面，已经处理过）。
                if let xmp = job.xmp, job.xmpAfter.allSatisfy(trashedIDs.contains), fm.fileExists(atPath: xmp.path) {
                    urls.append(xmp)
                }
                let move: (URL) throws -> Void = { url in
                    if let mover { try mover(url) } else { try fm.trashItem(at: url, resultingItemURL: nil) }
                }
                switch Self.trashFiles(job.id, urls, move: move) {
                case .trashed:
                    trashedIDs.insert(job.id)
                    try? fm.removeItem(at: URL(fileURLWithPath: job.previewPath))
                case .missing(let why):
                    failed.append(job.id)
                    failureReasons[job.id] = why
                case .failed(let why, let half):
                    failed.append(job.id)
                    failureReasons[job.id] = why
                    if let half { partial.append(half) }
                }
                let done = index + 1
                if done % 10 == 0 || done == total {
                    await MainActor.run { [weak self] in
                        self?.progressText = "移到废纸篓 \(done)/\(total)..."
                        self?.progressFraction = Double(done) / Double(total)
                    }
                }
            }

            let trashed = trashedIDs
            let failedIds = failed
            let failureNote = Self.trashFailureNote(trashed: trashed.count, failed: failed, reasons: failureReasons,
                                                    partial: partial)
            let keptShared = keptSidecars.filter { fm.fileExists(atPath: $0.path) }.count
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.progressFraction = nil
                self.items.removeAll { trashed.contains($0.id) }
                self.brokenPairNames.removeAll { trashed.contains($0) }
                for id in trashed {
                    self.overrides.removeValue(forKey: id)
                    self.acceptedIDs.remove(id)
                }
                self.dropAIMarks(trashed)
                self.saveOverrides()
                if !self.clientPicks.isDisjoint(with: trashed) {
                    self.clientPicks.subtract(trashed)
                    self.saveClientPicks()
                }
                self.dropXMPMarks(trashed)
                self.rebuildGroupSizes()
                self.purgeFromArtifacts(ids: trashed)
                self.applyThresholds()
                self.touchSessionIndex()
                self.isRunning = false
                self.postResultsChanged(previewsChanged: false)
                let skippedNote = Self.skippedRejectsNote(mismatched: mismatched, unseenRaw: unseenRaw)
                if flag.isSet {
                    self.progressText = "已取消: \(trashed.count) 张已移到废纸篓 (可恢复)，其余未动"
                    let notes = [failedIds.isEmpty ? nil : failureNote, skippedNote].compactMap { $0 }
                    if !notes.isEmpty { self.lastError = notes.joined(separator: "；") }
                } else if failedIds.isEmpty {
                    // 一段一段拼：一长串 + 和三元在 CI 的 Xcode 16 上类型检查会慢。
                    let hollowed = trashed.intersection(inCollage).count
                    let none = trashed.isEmpty && skippedNote != nil
                    var parts = [none ? "一张都没移" : "已把 \(trashed.count) 张废片移到废纸篓 (可恢复)"]
                    if keptForClient > 0 { parts.append("客户选中的 \(keptForClient) 张废片没动") }
                    if keptForCollage > 0 { parts.append("拼图 / 印样 / 方案里用到的 \(keptForCollage) 张没动") }
                    if hollowed > 0 { parts.append("其中 \(hollowed) 张用在拼图里，那些格子会空着（从废纸篓「放回原处」就回来）") }
                    if keptShared > 0 { parts.append("\(keptShared) 个 .xmp 同名的另一张照片还在用，留着没移") }
                    self.progressText = parts.joined(separator: "；")
                    if let skippedNote { self.lastError = skippedNote }
                } else {
                    self.lastError = [failureNote, skippedNote].compactMap { $0 }.joined(separator: "；")
                }
            }
        }
    }

    /// 移废片时故意没动的那几张，状态栏点名（没有 = nil）。
    nonisolated static func skippedRejectsNote(mismatched: [String], unseenRaw: [String]) -> String? {
        var notes: [String] = []
        if !mismatched.isEmpty {
            notes.append("\(mismatched.count) 张和分析时不是同一个文件 (同名照片换过了？)，没动: "
                         + FailureNames.list(mismatched, unit: "张") + " —— 点「重新分析」后再移")
        }
        if !unseenRaw.isEmpty {
            notes.append("\(unseenRaw.count) 张只是 JPG 坏了、RAW 还没看过，没动: "
                         + FailureNames.list(unseenRaw, unit: "张") + " —— 点「重新分析」改从 RAW 看")
        }
        return notes.isEmpty ? nil : notes.joined(separator: "；")
    }

    /// 移到废纸篓时一张只移走了一部分文件（审查 D03）：哪些已经在废纸篓、哪些还在原处。
    struct TrashPartial: Sendable, Equatable {
        let id: String
        let moved: [String]
        let left: [String]
    }

    /// 一张照片的几个文件（RAW、配对的 JPG、.xmp）移到废纸篓的结果。只有 .trashed 才算移走（进 trashedIDs、从结果里抹掉）。
    enum TrashOutcome: Equatable {
        case trashed
        /// 一个文件都没找到（外置盘没挂载、照片已被别处移走）：不算成功 —— 计入 trashedIDs 会把它从 manifest / VLM 结果里
        /// 永久剔除，而原图其实一张都没动，提示却说「已移到废纸篓 (可恢复)」。
        case missing(String)
        /// 抛错了：原因，和移走了一半的（RAW 已经进了废纸篓、配对的 JPG / .xmp 抛错）。照片照旧留在网格里（还有文件在原处），
        /// 再移一次时已经不在的那个会跳过、只移剩下的。
        case failed(String, TrashPartial?)
    }

    /// 逐个移（在的才移），`move` 在 app 里是 fm.trashItem；自检换成会抛错的假动作，不碰真的废纸篓。
    nonisolated static func trashFiles(_ id: String, _ urls: [URL], move: (URL) throws -> Void) -> TrashOutcome {
        let fm = FileManager.default
        var moved: [URL] = []
        do {
            for url in urls where fm.fileExists(atPath: url.path) {
                try move(url)
                moved.append(url)
            }
        } catch {
            let why = Diagnostics.describeIO(error, trash: true)
            guard !moved.isEmpty else { return .failed(why, nil) }
            let left = urls.filter { fm.fileExists(atPath: $0.path) }.map(\.lastPathComponent)
            return .failed(why, TrashPartial(id: id, moved: moved.map(\.lastPathComponent), left: left))
        }
        return moved.isEmpty ? .missing("文件不见了（外置盘没挂上，或者已经被别处移走）") : .trashed
    }

    /// 移到废纸篓有失败时状态栏那句：张数、前 3 张、原因（几种不同的分开数），移走了一半的单独说
    /// （照片留在网格里、再移一次只移剩下的）。名单和导出那几句同一个写法：多了写「等 N 张」（FailureNames.list，EC-08；以前写「…」）。
    nonisolated static func trashFailureNote(trashed: Int, failed: [String], reasons: [String: String],
                                             partial: [TrashPartial]) -> String {
        let names = FailureNames.list(failed, unit: "张")
        var note = "移到废纸篓: \(trashed) 成功, \(failed.count) 失败 (\(names))"
        note += Diagnostics.reasonSummary(failed.compactMap { reasons[$0] })
        if let first = partial.first {
            let moved = first.moved.joined(separator: "、")
            let left = first.left.isEmpty ? "其余文件" : first.left.joined(separator: "、")
            let example = partial.count > 1 ? "如 " : ""
            note += "；其中 \(partial.count) 张只移走了一部分（\(example)\(first.id)：\(moved) 已在废纸篓，\(left) 还在原处）"
                + "，照片留在网格里，处理好原因后再移一次会把剩下的也移走"
        }
        return note
    }

    /// Removes trashed ids from manifest/layer JSONs so reopening the app doesn't
    /// resurrect entries whose files are gone.
    private func purgeFromArtifacts(ids: Set<String>) {
        rememberGone(ids)
        func filterFile(_ name: String, arrayKey: String) {
            let url = sessionDir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let array = JSONRows.objects(json[arrayKey]) else { return }
            json[arrayKey] = array.filter { entry in
                guard let id = entry["id"] as? String else { return true }
                return !ids.contains(id)
            }
            if let out = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
                try? out.write(to: url, options: .atomic)
            }
        }
        filterFile("manifest.json", arrayKey: "photos")
        filterFile("layer1_results.json", arrayKey: "results")
        filterFile("layer2_results.json", arrayKey: "results")
        filterFile("appeal_results.json", arrayKey: "results")
    }

    /// 从结果里抹掉之前记下它们分析时的样子（manifest 的 photos_gone）：确认表、交付对照、备注还按 id 记着它们，以后
    /// 同名的新照片认走这个 id 时照样核对得出来。
    private func rememberGone(_ ids: Set<String>) {
        let url = sessionDir.appendingPathComponent("manifest.json")
        guard !ids.isEmpty, let data = try? Data(contentsOf: url),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let photos = JSONRows.objects(json["photos"]) else { return }
        var sizes: [String: Int] = [:]
        if let l1 = try? Data(contentsOf: sessionDir.appendingPathComponent("layer1_results.json")),
           let l1Json = try? JSONSerialization.jsonObject(with: l1) as? [String: Any] {
            for row in JSONRows.objects(l1Json["results"]) ?? [] {
                if let id = row["id"] as? String, let size = row["src_size"] as? Int { sizes[id] = size }
            }
        }
        var gone = (JSONRows.objects(json[ImageLoader.PreviousIDs.goneKey]) ?? [])
            .filter { !ids.contains($0["id"] as? String ?? "") }
        for photo in photos {
            guard let id = photo["id"] as? String, ids.contains(id), let size = sizes[id],
                  let time = photo["capture_time"] as? String, let raw = photo["raw_path"] as? String else { continue }
            gone.append(["id": id, "raw_path": raw, "decode_path": (photo["decode_path"] as? String) ?? raw,
                         "src_size": size, "capture_time": time])
        }
        guard !gone.isEmpty else { return }
        json[ImageLoader.PreviousIDs.goneKey] = gone
        if let out = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: url, options: .atomic)
        }
    }

    // MARK: - JPG export (交付用: 精选/可用重编码, 尺寸/锐化/色彩/去 GPS/文件名模板)

    /// Default JPG output folder: a subfolder of the shoot that listPhotos
    /// skips, so exporting never feeds the outputs back into the next analysis.
    /// 存储卡上的一场（审查 S07）没有默认目录（那是卡上的「导出JPG/」）：「导出到 导出JPG/」、精华的按钮跟着灰掉，
    /// 「其他文件夹…」选的也不能在卡上（exportJPEGs 里挡）。
    var defaultJPEGExportFolder: URL? {
        guard !isCardSession else { return nil }
        return photoDir?.appendingPathComponent(ImageLoader.jpegExportSubfolder)
    }

    /// 上一次 JPG / 精华导出写了什么（无头 --export-jpeg 打印用）。
    struct JPEGExportReport {
        let folder: URL
        let written: [URL]
        let overLimit: [String]
        let failed: [String]
        /// 这次开了几路、按哪一档定的（DeliveryConcurrency.Plan.label，PP-01）。
        var concurrency = ""
    }
    private(set) var lastJPEGExport: JPEGExportReport?
    /// 上一次 JPG / 精华导出完在访达里选中了什么（无头不弹访达，--export-jpeg 打印它；优化分析 UX-04）。
    private(set) var lastJPEGRevealed: URL?
    /// 上一次「几套一起导」每套的结果（GP-09，无头 --sets 打印）；一套的导出 / 精华是空的。
    private(set) var lastJPEGSets: [(name: String, report: JPEGExportReport)] = []

    /// 文件名模板要的字段：原名就是 id（以前固定的 {id}.jpg），日期 = 拍摄时间，星级 = 写进 XMP 的那个。
    func nameFields(_ item: BatchItem, index: Int, rank: Int?) -> DeliveryNaming.Fields {
        DeliveryNaming.Fields(original: item.id, index: index, date: item.captureTime, rank: rank,
                              camera: item.camera,
                              stars: Self.xmpRating(item, clientPick: clientPicks.contains(item.id)).stars)
    }

    /// 按判决（或给定 ids）选出要导的照片，保持顺序（精华按名次）。
    private func jpegExportItems(includeUsable: Bool, ids: [String]?) -> [BatchItem] {
        ids.map { $0.compactMap { item(withID: $0) } }
            ?? items.filter { $0.verdict == .pick || (includeUsable && $0.verdict == .usable) }
    }

    /// 文件名框旁边的预览：第一张导出来叫什么。
    func jpegNamePreview(_ options: DeliveryOptions, includeUsable: Bool, ids: [String]? = nil, ranked: Bool = false) -> String {
        guard let first = jpegExportItems(includeUsable: includeUsable, ids: ids).first else { return "（没有可导出的照片）" }
        return DeliveryNaming.render(options.nameTemplate, nameFields(first, index: 1, rank: ranked ? 1 : nil)) + ".jpg"
    }

    /// 精华 Top N：每次导到「精华/」下面一个新文件夹（Top20_2026-10-21_1530，重名加 -2）。以前固定写进
    /// 「精华/」、同名跳过、不清旧的：改了判决再导一次，掉出前 N 的还混在里面，而这个文件夹是要整个发出去的。
    /// 不删任何东西。
    func exportHighlights(count: Int, into base: URL, options: DeliveryOptions) {
        guard !isRunning else { return }
        let top = topPicks(count).ids
        guard !top.isEmpty else {
            lastError = "没有可导出的照片"
            return
        }
        let folder = Self.stampedFolder(in: base, stem: "Top\(top.count)")
        exportJPEGs(to: folder, includeUsable: true, options: options, ids: top, ranked: true,
                    label: base.lastPathComponent + "/" + folder.lastPathComponent)
    }

    /// `base` 下面一个还没人用的新文件夹：<stem>_2026-10-21_1530，重名加 -2、-3。只给名字，不建。
    private static func stampedFolder(in base: URL, stem: String) -> URL {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd_HHmm"
        let name = "\(stem)_\(stamp.string(from: Date()))"
        var folder = base.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: folder.path) {
            folder = base.appendingPathComponent("\(name)-\(n)")
            n += 1
        }
        return folder
    }

    /// 这几张按这套设置导出来各叫什么（不带扩展名）。
    private func jpegNames(_ chosen: [BatchItem], options: DeliveryOptions, ranked: Bool) -> [String] {
        chosen.enumerated().map { index, item in
            DeliveryNaming.render(options.nameTemplate, nameFields(item, index: index + 1, rank: ranked ? index + 1 : nil))
        }
    }

    /// `folder` 里本场上次导出还在的文件名（小写）。交付对照里记着的算；默认的「导出JPG/」里账本对不出（只留最近 30 次、
    /// 那一次没记上）而这次要用的名字已经占着的，也算上次导的。`names` 只在这后一种才算。
    private func previousExports(in folder: URL, names: () -> [String]) -> Set<String> {
        let recorded = DeliveryLedger.previousFiles(in: folder, records: deliveryRecords)
        guard recorded.isEmpty, let base = defaultJPEGExportFolder?.standardizedFileURL.path else { return recorded }
        let path = folder.standardizedFileURL.path
        guard path == base || path.hasPrefix(base + "/"),
              let listed = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        let present = listed.map { $0.lowercased() }.filter { $0.hasSuffix(".jpg") }
        guard !present.isEmpty else { return [] }
        return Set(names().map { "\($0).jpg".lowercased() }).intersection(present)
    }

    /// 导出 JPG 面板上按「导出到 导出JPG/」之前说的那一句：里面有上次导出的照片时这次会放到哪。没有 = nil。
    /// `sets` = 勾着的几套预设（空 = 按面板上这一套直接写进去）。
    func jpegPreviousNote(options: DeliveryOptions, sets: [(name: String, options: DeliveryOptions)], includeUsable: Bool,
                          ids: [String]? = nil, overwrite: Bool) -> String? {
        guard let base = defaultJPEGExportFolder else { return nil }
        let chosen = jpegExportItems(includeUsable: includeUsable, ids: ids)
        guard !chosen.isEmpty else { return nil }
        let targets = sets.isEmpty ? [(folder: base, options: options)]
            : zip(sets, JPEGPresetStore.folderNames(sets.map(\.name))).map {
                (folder: base.appendingPathComponent($0.1, isDirectory: true), options: $0.0.options)
            }
        let count = targets.reduce(0) { sum, target in
            sum + previousExports(in: target.folder) { jpegNames(chosen, options: target.options, ranked: false) }.count
        }
        guard count > 0 else { return nil }
        let name = ImageLoader.jpegExportSubfolder
        return overwrite
            ? "\(name)/ 里有上次导出的 \(count) 张：勾了覆盖，同名的换掉；这次没导的还留在里面"
            : "\(name)/ 里有上次导出的 \(count) 张：这次放进它里面的新文件夹（\(chosen.count)张_日期_时间），旧的不动"
    }

    /// Decodes from `decodePath` (the JPEG half of a RAW+JPEG pair, else the RAW itself via ImageIO's
    /// vendor decoders) and re-encodes with the delivery options (size / sharpen / color / GPS / quality).
    /// 文件名按模板（默认 {原名} = 以前的 {id}.jpg）；批内重名、目标里已有的另存 -2、-3（旧文件不动），
    /// 只有 `overwrite` 开着才覆盖目标里的同名文件（重新导一遍换个质量）。
    /// 目标里还有本场上次导出的照片时（没开覆盖），这次整个放进它里面的新文件夹（张数_日期_时间），旧的一个不动。
    /// `ids` 给定时只导这些、按给的顺序（精华 Top N 走这里，`ranked` = {名次} 按这个顺序），否则按判决选。
    /// 同一条通道：isRunning 守卫、并发上限、进度文字全部复用。
    func exportJPEGs(to folder: URL, includeUsable: Bool, options: DeliveryOptions, overwrite: Bool = false,
                     ids: [String]? = nil, ranked: Bool = false, label: String? = nil) {
        runJPEGExport(parent: folder, sets: [JPEGExportSet(name: nil, options: options, folder: folder)],
                      includeUsable: includeUsable, overwrite: overwrite, ids: ids, ranked: ranked, label: label)
    }

    /// 导出 JPG 的一套（GP-09）：这一套的设置、写进哪个文件夹；`name` = 预设名（nil = 面板上那一套，直接写进选的文件夹）。
    struct JPEGExportSet: Sendable {
        let name: String?
        let options: DeliveryOptions
        let folder: URL
    }

    /// 「一次导出勾选的几套」（优化分析 GP-09）：原尺寸给客户、小红书、朋友圈以前要导三遍。每套进 `folder` 下以预设名
    /// 命名的子文件夹（JPEGPresetStore.folderNames：去掉 / : 、重名加 -2），一套一套按顺序导（每套自己的路数），
    /// 一个进度、一次取消；交付对照每套记一次（文件夹是那一套的子文件夹）。
    func exportJPEGSets(to folder: URL, sets: [(name: String, options: DeliveryOptions)], includeUsable: Bool,
                        overwrite: Bool = false, ids: [String]? = nil) {
        let folders = JPEGPresetStore.folderNames(sets.map(\.name))
        let planned = zip(sets, folders).map { set, sub in
            JPEGExportSet(name: set.name, options: set.options, folder: folder.appendingPathComponent(sub, isDirectory: true))
        }
        guard !planned.isEmpty else { return }
        runJPEGExport(parent: folder, sets: planned, includeUsable: includeUsable, overwrite: overwrite, ids: ids,
                      ranked: false, label: nil)
    }

    /// 一套排好的活：这一套、每张写到哪、因为目标里已有而改名的张数。
    private struct PlannedJPEGSet: Sendable {
        let set: JPEGExportSet
        let jobs: [JPEGJob]
        let renamed: Int
    }

    private struct JPEGJob: Sendable {
        let id: String
        let source: URL
        let dest: URL
    }

    /// 一套导完的结果（导出顺序）。
    private struct JPEGSetOutcome: Sendable {
        let planned: PlannedJPEGSet
        let written: [URL]
        let failedIds: [String]
        let failures: [DeliveryRecord.Failure]
        let reasons: [String]
        let overIds: [String]
        let delivered: [DeliveryRecord.File]
        let concurrency: String
    }

    /// 导出 JPG / 精华 / 几套一起导共用的那条路。`sets` 只有一套、没名字 = 以前的导出 JPG / 精华（文案、交付对照一个字不变）。
    private func runJPEGExport(parent folder: URL, sets: [JPEGExportSet], includeUsable: Bool, overwrite: Bool,
                               ids: [String]?, ranked: Bool, label: String?) {
        guard !isRunning else { return }
        let chosen = jpegExportItems(includeUsable: includeUsable, ids: ids)
        guard !chosen.isEmpty else {
            lastError = "没有可导出的照片"
            return
        }
        // 拍摄文件夹本身（选文件夹的面板一打开就在这儿）或里面会被分析扫到的子文件夹：勾了覆盖，{原名}.jpg
        // 在不分大小写的 APFS 上就是原片 DSCF7207.JPG，原片被缩小版盖掉；不勾也会写进一堆 -2，下次分析当成新照片。
        // 「导出JPG/」和它下面（精华、几套一起导的子文件夹）不参与分析，照常。
        if let photoDir, ([folder] + sets.map(\.folder)).contains(where: { OriginalsCopier.insideAnalysis($0, shoot: photoDir) }) {
            lastError = "不能导出到拍摄文件夹里面：勾了覆盖会把原片换成导出的 JPG，不勾下次分析也会把它们当成新照片。" +
                "请用「导出到 \(ImageLoader.jpegExportSubfolder)/」，或选拍摄文件夹外面的文件夹"
            return
        }
        // 存储卡上的一场（审查 S07）：导出目标不能在卡上。
        if let why = cardDestinationRefusal(folder) {
            lastError = why
            return
        }
        // 目标里还有本场上次导出的照片：接着往里写，同名的另存 -2、整份翻倍，上次淘汰掉的也还混在里面。照精华 Top N 的
        // 做法在里面另建一个文件夹（几套一起导的子文件夹跟着放进去），旧的一个不动。精华本来每次就是新文件夹。
        // 勾了覆盖 = 用户要原地换同名的，照旧写进去；这次没导的那些还在，完成时说一声。
        var target = folder
        var sets = sets
        var previousNote = ""
        if !ranked {
            var found = 0
            var leftOver = 0
            for set in sets {
                let names = jpegNames(chosen, options: set.options, ranked: false)
                let old = previousExports(in: set.folder) { names }
                found += old.count
                leftOver += old.subtracting(names.map { "\($0).jpg".lowercased() }).count
            }
            if found > 0, !overwrite {
                let into = Self.stampedFolder(in: folder, stem: "\(chosen.count)张")
                sets = sets.map { set in
                    JPEGExportSet(name: set.name, options: set.options,
                                  folder: set.name == nil ? into
                                      : into.appendingPathComponent(set.folder.lastPathComponent, isDirectory: true))
                }
                target = into
                previousNote = "（\(folder.lastPathComponent)/ 里有上次导出的照片，这次另放一个新文件夹，旧的没动）"
            } else if leftOver > 0 {
                previousNote = "（上次导出的还有 \(leftOver) 张这次没导，仍在 \(folder.lastPathComponent)/ 里）"
            }
        }
        // 目标路径在开工前一次排好（并发的 worker 各自算会撞名）；几套各排各的（各自的文件名模板、各自的子文件夹）。
        var plans: [PlannedJPEGSet] = []
        for set in sets {
            let names = jpegNames(chosen, options: set.options, ranked: ranked)
            let plan = DeliveryNaming.plan(names, in: set.folder, overwrite: overwrite)
            let jobs = zip(chosen, plan.dests).map { JPEGJob(id: $0.0.id, source: URL(fileURLWithPath: $0.0.decodePath), dest: $0.1) }
            // 再兜一道：要覆盖的目标里有哪个就是原片（软链接过去的文件夹之类），整个不导。不覆盖时目标都是新名字。
            if overwrite, let hit = Self.firstOriginal(among: jobs.map(\.dest), originals: chosen) {
                lastError = "导出目标 \(hit.lastPathComponent) 就是原片，没有导出：请换一个文件夹"
                return
            }
            plans.append(PlannedJPEGSet(set: set, jobs: jobs, renamed: plan.renamed))
        }
        let multi = sets.count > 1 || sets.first?.name != nil
        let folderLabel = label ?? (target == folder ? folder.lastPathComponent
                                    : folder.lastPathComponent + "/" + target.lastPathComponent)
        let destination = target
        let note = previousNote
        let isHighlights = ranked
        // 交付对照（DeliveryLedger.swift）：收尾时把写出去的文件名 → 哪一张、原片在哪记进这一场的 exports.json。
        let originals = Dictionary(chosen.map { ($0.id, $0.rawPath) }, uniquingKeysWith: { first, _ in first })
        let ledger = deliveryLedgerPath
        isRunning = true
        lastError = nil
        lastJPEGExport = nil
        lastJPEGRevealed = nil
        lastJPEGSets = []
        cancelFlag = AnalysisEngine.CancelFlag()
        let flag = cancelFlag
        let total = chosen.count
        let grand = total * plans.count
        // 几百张整幅解码再编码，外接盘上要好几分钟：期间不让 Mac 闲置睡眠（优化分析 NR1）。
        let sleepGuard = longTasks.begin(isHighlights ? .highlights : .jpegExport)

        Task.detached { [weak self] in
            defer { sleepGuard.end() }  // 所有出口（建不了文件夹、取消、导完）都放掉
            var outcomes: [JPEGSetOutcome] = []
            var folderError: String?
            for (k, planned) in plans.enumerated() {
                if flag.isSet { break }
                let setFolder = planned.set.folder
                do {
                    try FileManager.default.createDirectory(at: setFolder, withIntermediateDirectories: true)
                } catch {
                    folderError = "无法创建导出文件夹「\(setFolder.lastPathComponent)」: \(Diagnostics.describeIO(error))"
                    break
                }
                // 几套时进度写「第 2/3 套「小红书」」，一套时和以前一样。
                let head = multi ? "导出 JPG 第 \(k + 1)/\(plans.count) 套「\(planned.set.name ?? "")」" : "导出 JPG"
                let base = k * total
                await MainActor.run { [weak self] in self?.progressText = "\(head) 0/\(total)..." }
                let outcome = await Self.writeJPEGSet(planned, isHighlights: isHighlights, originals: originals, flag: flag) { [weak self] done in
                    let overall = base + done
                    await MainActor.run { [weak self] in
                        // 点了取消以后还在写的几张写完时不改字：「正在取消...」一直留到收尾（以前每写完一张又盖回「导出 n/N」）。
                        guard let self, !self.cancelRequested else { return }
                        self.progressText = "\(head) \(done)/\(total)..."
                        self.progressFraction = Double(overall) / Double(grand)
                    }
                }
                outcomes.append(outcome)
            }
            let results = outcomes
            let createError = folderError
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.progressFraction = nil
                self.isRunning = false
                if multi {
                    self.finishJPEGSets(results, parent: destination, label: folderLabel, note: note, setCount: plans.count,
                                        cancelled: flag.isSet, createError: createError, ledger: ledger)
                    return
                }
                guard let only = results.first else {
                    // 建不了文件夹（以前的那一句，一个字不变）。
                    self.lastError = createError
                    return
                }
                let failedIds = only.failedIds
                let overIds = only.overIds
                let writtenFiles = only.written
                self.lastJPEGExport = JPEGExportReport(folder: destination, written: writtenFiles, overLimit: overIds,
                                                       failed: failedIds, concurrency: only.concurrency)
                let count = writtenFiles.count
                let renamed = only.planned.renamed
                let kept = renamed > 0 ? "（\(renamed) 张目标里已有同名，另存为 -2、-3…，旧文件没动）" : ""
                // 逐张失败的原因（盘满了、没有权限、原片不在了……）跟在张数后面，几种不同的分开数（审查 D03）。
                // 名单只列前 3 张、多了写「等 N 张」（EC-08）；全名单进交付对照（有写出去的那次）和日志。
                let failedNote = "JPG 导出: \(count) 成功, \(failedIds.count) 失败 (\(FailureNames.list(failedIds, unit: "张")))"
                    + Diagnostics.reasonSummary(only.reasons)
                if flag.isSet {
                    self.progressText = "导出已取消: 已写出 \(count) 张 → \(folderLabel)" + note
                    if !failedIds.isEmpty { self.lastError = failedNote }
                } else if failedIds.isEmpty {
                    let title = isHighlights ? "精华导出完成" : "JPG 导出完成"
                    self.progressText = "\(title): \(count) 张 → \(folderLabel)" + kept + note
                    if !overIds.isEmpty { self.lastError = DeliveryEncoder.overLimitNote(overIds, maxMB: only.planned.set.options.maxMB) }
                    // 做完在访达里选中导出的文件夹（精华是这次新建的 Top20_日期_时间，名字事先不知道），下一步就是拖去发；
                    // 和高 ISO、水印、拼图导出一样只在全部成功时弹（UX-04）。确认表、复制原片的位置是刚在面板里自己挑的，不弹。
                    self.lastJPEGRevealed = destination
                    AppRuntime.revealInFinder([destination])
                } else {
                    self.lastError = failedNote
                    // 有失败的照样要说清写出去的在哪（另放了新文件夹时尤其）。
                    if !note.isEmpty { self.progressText = "JPG 导出结束: \(count) 张 → \(folderLabel)" + note }
                }
                self.recordDelivery(isHighlights ? .highlights : .jpeg, folder: destination, files: only.delivered, into: ledger,
                                    failed: only.failures)
            }
        }
    }

    /// 导一套：Width-limited TaskGroup（先排 `workers` 个，完一个补一个），路数按这一套走哪条路、每路要多少内存定
    /// （优化分析 PP-01，见 DeliveryConcurrency）：原尺寸边解边编、整幅解放开到核数 − 2（整幅的按物理内存封顶），
    /// 缩到原图一半以内的卡在硬件解码器上、RAW 没量过，照旧 4 路。`progress(done)` 每写完一张回一次。
    private nonisolated static func writeJPEGSet(_ planned: PlannedJPEGSet, isHighlights: Bool, originals: [String: String],
                                                 flag: AnalysisEngine.CancelFlag,
                                                 progress: @escaping @Sendable (Int) async -> Void) async -> JPEGSetOutcome {
        let jobs = planned.jobs
        let options = planned.set.options
        let total = jobs.count
        let plan = DeliveryConcurrency.jpegExport(sources: jobs.map(\.source), options: options)
        let workers = plan.workers
        AppLog.info("delivery", "\(isHighlights ? "精华" : "JPG") 导出 \(total) 张：并发 \(plan.label)")
        var failed: [String] = []
        var failureReasons: [String: String] = [:]
        var overLimit: [String] = []
        var written: [URL] = []
        var done = 0
        var iterator = jobs.makeIterator()
        await withTaskGroup(of: (String, URL, DeliveryEncoder.Outcome).self) { group in
            func addNext() {
                guard !flag.isSet, let job = iterator.next() else { return }
                group.addTask {
                    (job.id, job.dest, Self.writeJPEG(from: job.source, to: job.dest, options: options))
                }
            }
            for _ in 0..<workers { addNext() }
            for await (id, dest, outcome) in group {
                switch outcome {
                case .ok: written.append(dest)
                case .overLimit: written.append(dest); overLimit.append(id)
                case .failed(let why): failed.append(id); failureReasons[id] = why
                }
                done += 1
                await progress(done)
                addNext()
            }
        }
        // 按导出顺序（几个 worker 谁先失败不一定，状态栏那句每次一样）。
        let failedSet = Set(failed)
        let failedIds = jobs.map(\.id).filter(failedSet.contains)
        let failures = failedIds.map { DeliveryRecord.Failure(id: $0, reason: failureReasons[$0] ?? "") }
        if !failures.isEmpty {
            let all = failures.map { $0.reason.isEmpty ? $0.id : "\($0.id)（\($0.reason)）" }
            AppLog.warning("delivery", "\(isHighlights ? "精华" : "JPG") 导出失败 \(failures.count) 张 → "
                           + "\(planned.set.folder.path)：" + all.joined(separator: ", "))
        }
        // 按导出顺序（精华按名次）；取消了也记已经写出去的那些，文件都在。
        let writtenPaths = Set(written.map(\.path))
        let delivered = jobs.filter { writtenPaths.contains($0.dest.path) }.map {
            DeliveryRecord.File(file: $0.dest.lastPathComponent, id: $0.id, original: originals[$0.id] ?? $0.source.path)
        }
        return JPEGSetOutcome(planned: planned, written: written.sorted { $0.lastPathComponent < $1.lastPathComponent },
                              failedIds: failedIds, failures: failures, reasons: failedIds.compactMap { failureReasons[$0] },
                              overIds: overLimit, delivered: delivered, concurrency: plan.label)
    }

    /// 几套一起导的收尾（GP-09）：状态栏一句说几套、每套几张；失败按套列；全部成功才在访达里选中外面那层文件夹；
    /// 交付对照每套记一次。`lastJPEGExport` 是合起来的（文件夹 = 外面那层），`lastJPEGSets` 是每套的（无头 --sets 打印）。
    private func finishJPEGSets(_ results: [JPEGSetOutcome], parent: URL, label: String, note: String, setCount: Int,
                                cancelled: Bool, createError: String?, ledger: URL) {
        let reports = results.map {
            JPEGExportReport(folder: $0.planned.set.folder, written: $0.written, overLimit: $0.overIds, failed: $0.failedIds,
                             concurrency: $0.concurrency)
        }
        lastJPEGSets = zip(results, reports).map { (name: $0.0.planned.set.name ?? "", report: $0.1) }
        lastJPEGExport = JPEGExportReport(folder: parent, written: reports.flatMap(\.written), overLimit: reports.flatMap(\.overLimit),
                                          failed: reports.flatMap(\.failed), concurrency: reports.map(\.concurrency).joined(separator: "；"))
        let count = reports.reduce(0) { $0 + $1.written.count }
        let names = results.map { $0.planned.set.folder.lastPathComponent + "/" }.joined(separator: "、")
        let renamed = results.reduce(0) { $0 + $1.planned.renamed }
        let kept = renamed > 0 ? "（\(renamed) 张目标里已有同名，另存为 -2、-3…，旧文件没动）" : ""
        // 失败按套列：「小红书 1 张（DSCF7208）；朋友圈 2 张（…）」。
        let failedSets = results.filter { !$0.failedIds.isEmpty }
        let failedCount = failedSets.reduce(0) { $0 + $1.failedIds.count }
        let perSet = failedSets.map { "\($0.planned.set.name ?? "") \($0.failedIds.count) 张（\(FailureNames.list($0.failedIds, unit: "张"))）" }
        let failedNote = "JPG 导出 \(setCount) 套: \(count) 张成功, \(failedCount) 张失败 — " + perSet.joined(separator: "；")
            + Diagnostics.reasonSummary(results.flatMap(\.reasons))
        if cancelled {
            progressText = "导出已取消: 已写出 \(count) 张 → \(label)（\(results.count)/\(setCount) 套）" + note
            if failedCount > 0 { lastError = failedNote }
        } else if failedCount == 0 && createError == nil {
            let each = Set(reports.map(\.written.count)).count == 1 ? "\(setCount) 套 × \(reports.first?.written.count ?? 0) 张"
                : "\(setCount) 套共 \(count) 张"
            progressText = "JPG 导出完成: \(each) → \(label)/ 下的 \(names)" + kept + note
            let over = results.filter { !$0.overIds.isEmpty }
            if let first = over.first {
                lastError = DeliveryEncoder.overLimitNote(over.flatMap(\.overIds), maxMB: first.planned.set.options.maxMB)
            }
            // 全部成功：在访达里选中外面那层（几个子文件夹都在里面，UX-04 同一个规矩）。
            lastJPEGRevealed = parent
            AppRuntime.revealInFinder([parent])
        } else {
            progressText = "JPG 导出结束: \(results.count)/\(setCount) 套 · \(count) 张 → \(label)/" + note
            lastError = failedCount > 0 ? failedNote : nil
        }
        if let createError { lastError = (lastError.map { $0 + "；" } ?? "") + createError }
        for result in results {
            recordDelivery(.jpeg, folder: result.planned.set.folder, files: result.delivered, into: ledger, failed: result.failures)
        }
    }

    /// `dests` 里第一个和某张原片（RAW 或 JPG）是同一个文件的；按设备号 + inode 比，大小写、软链接都骗不过。
    /// 原片先 stat 一遍放进集合，几千张也只是几千次 stat。
    private static func firstOriginal(among dests: [URL], originals: [BatchItem]) -> URL? {
        func fileID(_ path: String) -> String? {
            var st = stat()
            return stat(path, &st) == 0 ? "\(st.st_dev):\(st.st_ino)" : nil
        }
        let ids = Set(originals.flatMap { [$0.rawPath, $0.decodePath] }.compactMap(fileID))
        return dests.first { fileID($0.path).map(ids.contains) ?? false }
    }

    /// Explicit decode → re-encode (NOT CGImageDestinationAddImageFromSource,
    /// which may copy the compressed stream and silently ignore the quality
    /// setting for JPEG→JPEG). Source properties ride along so EXIF and
    /// the orientation tag survive (GPS too unless stripGPS); pixels are written
    /// un-rotated with the tag, exactly like the camera did.
    ///
    /// 不锐化 + 保留色彩 + 不去 GPS + 不限体积 = 以前那条路，一个字节不变。缩小且要锐化时走 SharpRenderer
    /// （Lanczos + USM，渲染时直接出 sRGB 或源色彩空间）；不锐化但要 sRGB 的，解出来再真转换一次。
    nonisolated static func writeJPEG(from source: URL, to dest: URL, options: DeliveryOptions) -> DeliveryEncoder.Outcome {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil),
              CGImageSourceGetCount(src) > 0
        else { return .failed(Self.unreadableSourceReason(source)) }
        var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        // 属性字典这条路，ImageIO 按 EXIF/TIFF 现编 XMP，原图的 XMP 包不跟过来 —— 拿掉 {GPS} 就是全拿掉了。
        // 拍摄时间、机身、镜头、版权、方向都留着。
        if options.stripGPS { props.removeValue(forKey: kCGImagePropertyGPSDictionary) }
        let keepColor = options.effectiveColor == .keep
        // 相机直出的 Adobe RGB（没嵌 ICC）先认回 Adobe RGB（CameraColor）：转 sRGB 时才真转换，保留色彩空间时
        // 嵌上 Adobe RGB 的 ICC —— 以前这条把它标成 sRGB 写出去，出来发灰。ImageIO 认错的色彩描述不能带过去。
        let assumed = CameraColor.assumed(url: source, source: src, props: props)
        if assumed != nil { props.removeValue(forKey: kCGImagePropertyProfileName) }

        let image: CGImage?
        var rendered = false
        let full = WatermarkEngine.uprightSize(of: src)
        let size = options.sizeValue
        if let maxPixel = size.longEdgeCap(width: Double(full?.width ?? 0), height: Double(full?.height ?? 0)) {
            let downscaled = full.map { maxPixel < max($0.width, $0.height) } ?? false
            // 缩小了才锐化（原图本来就比框小的不放大、不锐化）。
            let sharpened = downscaled && options.sharpen != .off
                ? SharpRenderer.deliveryDownscale(src, url: source, longEdge: maxPixel, sharpen: options.sharpen,
                                                  keepColor: keepColor)?.image
                : nil
            rendered = sharpened != nil
            // Resized path: thumbnail WITH transform bakes the rotation into the
            // pixels, so the orientation tag must be stripped — keeping it would
            // double-rotate in every viewer. 和 ImageIO 带变换逐字节一样（整幅 / 正好一半等才走 vImage，PP-02）。
            image = sharpened ?? UprightDecode.thumbnail(src, url: source, maxPixel: maxPixel)
            props.removeValue(forKey: kCGImagePropertyOrientation)
            if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff.removeValue(forKey: kCGImagePropertyTIFFOrientation)
                props[kCGImagePropertyTIFFDictionary] = tiff
            }
        } else {
            image = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        }
        guard var image else { return .failed("解不开原片（文件损坏或格式不支持）") }
        // 锐化那条已经在渲染时认过、转过了。
        if !rendered { image = SharpRenderer.retagged(image, as: assumed) }
        // 网络 / 微信：Adobe RGB、P3 真转换成 sRGB（平台丢了 ICC 按 sRGB 显示也不发灰），EXIF 色彩空间跟着改。
        if !keepColor, SharpRenderer.needsSRGBConversion(image.colorSpace) {
            guard let converted = SharpRenderer.convertedToSRGB(image) else { return .failed("转成 sRGB 失败") }
            image = converted
        }
        if !keepColor, image.colorSpace?.name == CGColorSpace.sRGB,
           var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
           (exif[kCGImagePropertyExifColorSpace] as? Int) != 1 {
            exif[kCGImagePropertyExifColorSpace] = 1
            props[kCGImagePropertyExifDictionary] = exif
            props.removeValue(forKey: kCGImagePropertyProfileName)
        }
        let finalImage = image
        return DeliveryEncoder.write(to: dest, quality: options.quality, maxBytes: options.maxBytes) { out, quality in
            props[kCGImageDestinationLossyCompressionQuality] = quality
            CGImageDestinationAddImage(out, finalImage, props as CFDictionary)
        }
    }

    /// 原片打不开时说是哪一种（审查 D03）：不在了（盘没挂上、被移走）、没有权限读、还是在但解不开。
    nonisolated static func unreadableSourceReason(_ source: URL) -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: source.path) { return "原片不在了（所在的盘没挂上，或者被移走、改名了）" }
        if !fm.isReadableFile(atPath: source.path) { return "没有权限读原片" }
        return "解不开原片（文件损坏或格式不支持）"
    }

    // MARK: - 高ISO RAW export (降噪流程: PureRAW / LR AI 降噪只吃 RAW)

    /// Photos matching the high-ISO export criteria: RAWs to copy + the count of
    /// matching JPEG-only photos (surfaced as "won't be copied" info). ONE
    /// implementation shared by the sheet's live numbers and the actual export,
    /// so the preview count can never drift from what gets copied.
    func highISOMatches(minISO: Int, keepersOnly: Bool) -> (raws: [BatchItem], jpegOnly: Int) {
        var raws: [BatchItem] = []
        var jpegOnly = 0
        for item in items {
            guard let iso = item.exif?.iso, iso >= minISO else { continue }
            if keepersOnly && item.verdict == .reject { continue }
            if ImageLoader.rawExtensions.contains(URL(fileURLWithPath: item.rawPath).pathExtension.lowercased()) {
                raws.append(item)
            } else {
                jpegOnly += 1
            }
        }
        return (raws, jpegOnly)
    }

    /// COPIES (never moves — the session's paths must stay valid) the RAW of
    /// every photo at/above `minISO` into "<拍摄文件夹>/高ISO降噪". That subfolder
    /// is excluded from analysis scans, so re-running 开始分析 won't double-count.
    /// 平铺，同名不同内容的另存 -2（不同子文件夹里同名的 RAW 不再互相顶掉）；一模一样的跳过；目标里的文件一个不删
    /// （见 HighISOCopier）。只复制 RAW 本身。同一块 APFS 盘上是克隆、不多占空间；要实打实复制的，开工前先查剩余空间，
    /// 不够就一个都不复制；复制到一半盘满了就停，不再一个个试，点名没复制的。
    func exportHighISORaws(minISO: Int, keepersOnly: Bool) {
        guard !isRunning, let photoDir else { return }
        // 存储卡上（审查 S07）：「高ISO降噪/」就在卡上。
        if let why = cardWriteRefusal("高 ISO RAW 会复制到卡上的「\(ImageLoader.denoiseSubfolder)」文件夹，这里不复制") {
            lastError = why
            return
        }
        let (raws, jpegOnly) = highISOMatches(minISO: minISO, keepersOnly: keepersOnly)
        guard !raws.isEmpty else {
            lastError = "没有 ISO ≥ \(minISO) 的 RAW"
                + (jpegOnly > 0 ? " (\(jpegOnly) 张符合但只有 JPG)" : "")
            return
        }
        isRunning = true
        lastError = nil
        let destDir = photoDir.appendingPathComponent(ImageLoader.denoiseSubfolder)
        let sources = raws.map { URL(fileURLWithPath: $0.rawPath) }
        let total = sources.count
        cancelFlag = AnalysisEngine.CancelFlag()
        let flag = cancelFlag
        // 跨盘实打实复制几百个 RAW：期间不让 Mac 闲置睡眠（优化分析 NR1）。
        let sleepGuard = longTasks.begin(.highISO)

        Task.detached { [weak self] in
            defer { sleepGuard.end() }  // 所有出口（空间不够、建不了文件夹、盘满、取消、复制完）都放掉
            let fm = FileManager.default
            var copied = 0, existed = 0
            var renamed: [String] = []
            var partialLeftovers = 0
            var failed: [String] = []
            var stoppedFull: [String] = []   // 盘满的那个 + 后面没试的
            // 空间预检在建文件夹之前：不够就什么都不留。
            let need = HighISOCopier.bytesToCopy(sources, into: destDir)
            if let why = HighISOCopier.spaceRefusal(need, near: destDir) {
                await MainActor.run { [weak self] in
                    self?.lastError = why
                    self?.isRunning = false
                }
                return
            }
            do {
                try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            } catch {
                await MainActor.run { [weak self] in
                    self?.lastError = "创建 \(ImageLoader.denoiseSubfolder) 文件夹失败: \(error.localizedDescription)"
                    self?.isRunning = false
                }
                return
            }
            for (index, src) in sources.enumerated() {
                if flag.isSet { break }
                let (outcome, partialLeftover) = HighISOCopier.copy(src, to: destDir, cancel: flag)
                switch outcome {
                case .copied(let name, let wasRenamed):
                    copied += 1
                    if wasRenamed { renamed.append(name) }
                    if partialLeftover { partialLeftovers += 1 }
                case .existed:
                    existed += 1  // 上次复制的、一模一样：跳过
                case .diskFull(let name):
                    stoppedFull = [name] + sources[(index + 1)...].map(\.lastPathComponent)
                case .failed(let why):
                    failed.append(why)
                case .cancelled:
                    break      // flag 已经立起来，下一轮就停
                }
                let done = index + 1
                await MainActor.run { [weak self] in
                    self?.progressText = "复制 RAW \(done)/\(total)..."
                    self?.progressFraction = Double(done) / Double(total)
                }
                if !stoppedFull.isEmpty { break }   // 盘满了：后面的不再一个个写到满、再删掉
            }

            let copiedCount = copied
            let existedCount = existed
            let renamedNames = renamed
            let partialCount = partialLeftovers
            let summaryFailed = failed
            let notCopied = stoppedFull
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.progressFraction = nil
                self.isRunning = false
                var parts = [(flag.isSet ? "已取消: 已复制 " : "已复制 ") + "\(copiedCount) 个 RAW → \(ImageLoader.denoiseSubfolder)/"]
                if existedCount > 0 { parts.append("\(existedCount) 个已存在跳过") }
                if !renamedNames.isEmpty {
                    let shown = FailureNames.list(renamedNames, unit: "个")
                    parts.append("\(renamedNames.count) 个和文件夹里的同名文件内容不一样，另存为 \(shown)" +
                                 "（多半是不同子文件夹里同名的 RAW）")
                }
                if partialCount > 0 {
                    parts.append("其中 \(partialCount) 个原名的文件是旧版复制中断留下的半截，没删，核对后可以删掉")
                }
                if jpegOnly > 0 { parts.append("\(jpegOnly) 张只有 JPG 未复制") }
                // 名单只列前 3 个、多了写「等 N 个」（EC-08）；全名单写进日志。
                if !notCopied.isEmpty || !summaryFailed.isEmpty {
                    let all = (notCopied.map { $0 + "：没复制（盘满了）" } + summaryFailed).joined(separator: ", ")
                    AppLog.warning("delivery", "高ISO RAW 没复制成 \(notCopied.count + summaryFailed.count) 个 → \(destDir.path)：" + all)
                }
                if !notCopied.isEmpty {
                    let shown = FailureNames.list(notCopied, unit: "个")
                    let others = summaryFailed.isEmpty ? "" : "，另 \(summaryFailed.count) 个失败 (\(FailureNames.list(summaryFailed, unit: "个")))"
                    self.lastError = "高ISO RAW: 目标盘满了，停下了 —— 已复制 \(copiedCount) 个，\(notCopied.count) 个没复制 (\(shown))"
                        + others + "。腾出空间后再点一次，复制好的会跳过"
                } else if summaryFailed.isEmpty {
                    self.progressText = parts.joined(separator: " · ")
                    AppRuntime.revealInFinder([destDir])
                } else {
                    self.lastError = "高ISO RAW: \(copiedCount) 成功, \(summaryFailed.count) 失败 (\(FailureNames.list(summaryFailed, unit: "个")))"
                }
            }
        }
    }

    // MARK: - XMP export (native — writes sidecars directly, manual overrides included)

    /// 写 XMP 写哪些。`.all`：整场（菜单「全部重写 XMP」，也补被删掉、被别的软件整份覆盖的 sidecar，合并不了的再试一次）；
    /// `.changed`：只写和上次写进去的不一样的（状态栏「XMP 待更新 N 张」，挑法同 xmpNeedsWrite）—— 其余的一个字节不碰，
    /// 在 LR / C1 里改过星级、这边没动的照片不会被盖回去，几千张的场次也不用整场重读重写。
    enum XMPExportScope {
        case all, changed
    }

    func exportXMP(_ scope: XMPExportScope = .all) {
        guard !isRunning, !items.isEmpty else { return }
        // 存储卡上（审查 S07）：.xmp 会写在卡上，正式导卡时 .xmp 当成相机的配套文件不导（CardImporter.sidecarExtensions）。
        // 无头 --export-xmp 走的也是这里，一样不写。
        if let why = cardWriteRefusal("XMP 会写在卡上，正式导入时不带 .xmp（星级、色标带不过去），这里不写") {
            lastError = why
            return
        }
        // 上次写 XMP 的记录在、却读不进来（NR4）：「只写改了的」没法挑，往下走就成了整场写、把 LR 里改过的星级盖回去 ——
        // 不写，说清楚。要整场重写的用菜单那一项（用户明说的）。
        if scope == .changed, let unknown = xmpStateUnknown {
            lastError = "没写 XMP：\(unknown)，说不清哪些照片改过、只更新哪几张。要整场重写用菜单「全部重写 XMP」" +
                "（在 LR / C1 里改过的星级会被盖回去）"
            return
        }
        isRunning = true
        lastError = nil
        // 只写改了的：和「XMP 待更新」同一个判断。从没写过（xmpState == nil、xmp_state.json 不在）时状态栏不提醒，
        // 走到这里就按整场写；在、却读不进来的上面已经挡了。
        let chosen: [BatchItem]
        if scope == .changed, let state = xmpState {
            chosen = items.filter { Self.xmpNeedsWrite($0, state: state, clientPick: clientPicks.contains($0.id)) }
        } else {
            chosen = items
        }
        let untouched = items.count - chosen.count
        // 同一个 .xmp 对应好几张（同目录同名、各自成片：HEIC+JPG、RAF 旁边的 DNG、JPG+TIF）：写哪张的星级色标都会盖掉
        // 另一张，整组不写、点名。按整场找（只写改了的也一样：改了的那张和没改的那张共用一个文件）。
        let sharedGroups = SidecarSharing.sharedGroups(items.map { ($0.id, $0.rawPath) })
        let sharedIDs = Set(sharedGroups.flatMap { $0 })
        let chosenIDs = Set(chosen.map(\.id))
        let sharedInScope = sharedGroups.filter { $0.contains(where: chosenIDs.contains) }
        let sharedNames: [String] = sharedInScope.map { group in
            group.compactMap { item(withID: $0).map { URL(fileURLWithPath: $0.rawPath).lastPathComponent } }
                .joined(separator: " + ")
        }
        let sharedPhotoCount = sharedInScope.reduce(0) { $0 + $1.count }
        // 只写改了的不重试上次旁边是别的软件的 XMP、合并不了的那些（它们不算「待更新」），完成时说一声。
        let foreignLeft: Int
        if scope == .changed, let state = xmpState, !state.foreign.isEmpty {
            foreignLeft = items.filter { state.foreign.contains($0.id) }.count
        } else {
            foreignLeft = 0
        }
        // Verdicts/overrides live on the main actor, so the sidecar contents are
        // derived here; the detached task is pure file IO (thousands of atomic
        // writes on a big shoot would otherwise freeze the UI for seconds).
        let jobs: [XMPJob] = chosen.filter { !sharedIDs.contains($0.id) }.map { item in
            // Red = the cross-app 淘汰 color — filterable in LR AND Capture One.
            // 客户选中的是紫色（压过绿 / 红），星级不变。
            let (stars, label) = Self.xmpRating(item, clientPick: clientPicks.contains(item.id))
            let xmpURL = URL(fileURLWithPath: item.rawPath).deletingPathExtension().appendingPathExtension("xmp")
            let reason = item.verdict == .reject ? item.rejectReasons.joined(separator: "; ") : ""
            // 上次写进去的色标（精选绿 / 废片红 / 客户选中紫）：这次没有色标时，别人的 sidecar 里还是这个色就拿掉；
            // 已经是别的色（你后来在 LR 里改的）就不动。
            let lastLabel = xmpState?.marks[item.id].flatMap(Self.writtenLabel)
            return XMPJob(id: item.id, url: xmpURL, content: Self.xmpContent(rating: stars, label: label, reason: reason),
                          stars: stars, label: label, lastLabel: lastLabel,
                          lightroomBlind: SidecarSharing.lightroomBlindFormat(rawPath: item.rawPath))
        }
        let files = Dictionary(chosen.map { ($0.id, (raw: $0.rawPath, decode: $0.decodePath, broken: $0.brokenPairPath)) },
                               uniquingKeysWith: { first, _ in first })
        let data = sessionDir
        let total = jobs.count
        // 写完记下「每张这次写进去的是什么」，之后判决 / 星级 / 客户选中再变就提醒重写（状态栏）。
        let marks = Dictionary(chosen.map { ($0.id, Self.xmpMark($0, clientPick: clientPicks.contains($0.id))) },
                               uniquingKeysWith: { first, _ in first })
        cancelFlag = AnalysisEngine.CancelFlag()
        let flag = cancelFlag
        // 开头就把进度条立起来：以前要等第 50 张自己的 sidecar 写完才第一次刷新，整场都是别的软件的 XMP 时一直没有进度条。
        progressText = "写入 XMP 0/\(total)..."
        progressFraction = total > 0 ? 0 : nil

        Task.detached { [weak self] in
            var written = 0
            var merged = 0
            var unchanged = 0
            // Lightroom Classic only reads .xmp sidecars for proprietary RAW; for
            // JPEG/TIFF/DNG it expects the metadata embedded. Capture One reads
            // sidecars for everything. Say so instead of reporting a clean success.
            // 按这次真写进去（或本来就对）的数，格式记下来点名。
            var lightroomBlind = 0
            var blindFormats = Set<String>()
            var writtenIDs: [String] = []
            var preserved: [String] = []
            var failed: [String] = []
            var failureReasons: [String] = []
            var mismatched: [String] = []
            let analyzed = SessionLocation.AnalyzedFiles(sessionDir: data)
            for (index, job) in jobs.enumerated() {
                if flag.isSet { break }
                // 写之前核对：同一个路径上换了别的照片（没重新分析）的，旧照片的星级不能写到新照片旁边。
                let replaced = files[job.id].map {
                    analyzed.isReplaced(id: job.id, rawPath: $0.raw, decodePath: $0.decode, brokenPath: $0.broken)
                } ?? false
                // 合并、原样保留、写失败、没变都走到下面同一个进度更新（以前合并和保留两路 continue 跳过了它）。
                let outcome: XMPWriteOutcome = replaced ? .replaced : Self.writeSidecar(job)
                switch outcome {
                case .replaced:
                    mismatched.append(job.id)
                case .written:
                    written += 1
                    writtenIDs.append(job.id)
                case .merged:
                    merged += 1
                    writtenIDs.append(job.id)
                case .unchanged:
                    // 盘上已经是这一份：照样记成已同步，只是没重写（文件时间不变）。
                    unchanged += 1
                    writtenIDs.append(job.id)
                case .preserved:
                    preserved.append(job.id)
                case .failed(let why):
                    failed.append(job.id)
                    failureReasons.append(why)
                }
                if let format = job.lightroomBlind, outcome.landed {
                    lightroomBlind += 1
                    blindFormats.insert(format)
                }
                let done = index + 1
                if done % 50 == 0 || done == total {
                    await MainActor.run { [weak self] in
                        self?.progressText = "写入 XMP \(done)/\(total)..."
                        self?.progressFraction = Double(done) / Double(total)
                    }
                }
            }

            let writtenCount = written
            let mergedCount = merged
            let unchangedCount = unchanged
            let blindCount = lightroomBlind
            let blindNames = blindFormats.sorted().joined(separator: "/")
            let writtenIds = writtenIDs
            let preservedIds = preserved
            let failedIds = failed
            let mismatchedIds = mismatched
            let reasonText = Diagnostics.reasonSummary(failureReasons, unit: "个")
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.progressFraction = nil
                self.isRunning = false
                // 只记真正写进去的（合并了星级色标的也算；取消、个别写失败也照记已写的那些）；
                // 合并不了、没碰的那些记成「不归我们管」，不算过期 —— 这次结果里点名说了。
                // 共用 .xmp 的那几张：不记成已同步（以前的版本给两张都记过），也不当别人的 —— 一直算「待更新」、每次点名，
                // 直到挪开其中一张；单独记一份，状态栏说清楚这几张是写不了、不是忘了写。
                let sharedChanged = sharedIDs != (self.xmpState?.sharedSidecar ?? [])
                if !writtenIds.isEmpty || !preservedIds.isEmpty || sharedChanged {
                    var state = self.xmpState ?? XMPState()
                    for id in writtenIds {
                        state.marks[id] = marks[id]
                        state.foreign.remove(id)
                    }
                    for id in preservedIds {
                        state.marks[id] = nil
                        state.foreign.insert(id)
                    }
                    for id in sharedIDs {
                        state.marks[id] = nil
                        state.foreign.remove(id)
                    }
                    state.sharedSidecar = sharedIDs.isEmpty ? nil : sharedIDs
                    if !writtenIds.isEmpty { state.writtenAt = Date() }
                    self.saveXMPState(state)
                }
                // 写的这段时间里判决可能又变了：按现在的判决重数一遍。
                self.derived.xmpStaleCount = self.xmpStale(in: self.items)
                let done = writtenCount + mergedCount + unchangedCount
                let mergedNote = "其中 \(mergedCount) 个是其它软件的 XMP，只改了星级/色标，调色、关键字等原样保留"
                // 没写进去的要说出来，不能混在「完成」里、也不能被写失败的提示盖掉：这几张在 LR/C1 里还是旧星级。
                var keptNote: String?
                if !preservedIds.isEmpty {
                    let names = FailureNames.list(preservedIds, unit: "张")
                    keptNote = "\(preservedIds.count) 张没写星级 (\(names))：旁边已有其它软件的 XMP，" +
                        "格式读不全、合并怕写丢调色，原样保留了 —— 这几张请在 LR/C1 里自己标"
                }
                // 同名冲突单独一条，不混进「没写星级」「失败」：原因和办法都不一样。
                var sharedNote: String?
                if sharedPhotoCount > 0 {
                    let shown = FailureNames.list(sharedNames, unit: "组", separator: "、")
                    sharedNote = "同名冲突 \(sharedPhotoCount) 张没写 XMP (\(shown))：同一个文件夹里同名不同格式的照片共用一个 .xmp，" +
                        "写哪张的星级色标都会盖掉另一张 —— 这几张请在 LR/C1 里自己标，或者把其中一张挪到别的文件夹再重新分析"
                }
                var replacedNote: String?
                if !mismatchedIds.isEmpty {
                    replacedNote = "\(mismatchedIds.count) 张和分析时不是同一个文件 (同名照片换过了？)，没写 XMP: " +
                        FailureNames.list(mismatchedIds, unit: "张") + " —— 点「重新分析」后再写"
                }
                let warning = [replacedNote, keptNote, sharedNote].compactMap { $0 }.joined(separator: "；")
                var notes: [String] = []
                if unchangedCount > 0 && scope == .changed {
                    notes.append("其中 \(unchangedCount) 个盘上本来就是这样，没重写")
                }
                if mergedCount > 0 { notes.append(mergedNote) }
                if foreignLeft > 0 {
                    notes.append("上次没写进去的 \(foreignLeft) 张（旁边是其它软件的 XMP、合并不了）这次没重试，" +
                                 "「导出 › 全部重写 XMP」会再试")
                }
                if blindCount > 0 {
                    notes.append("注意 \(blindCount) 张是 \(blindNames)：Lightroom Classic 不读这些格式旁边的 .xmp" +
                                 "（它只认文件里内嵌的元数据；Capture One 能读）—— 要在 LR 里按判决筛，" +
                                 "用「客户 › 复制文件名」粘到图库筛选器「文本 › 文件名」")
                }
                if failedIds.isEmpty {
                    var summary: String
                    if scope == .changed {
                        summary = flag.isSet ? "XMP 已取消: 已更新 \(done) 张" : "XMP 已更新 \(done) 张，其余 \(untouched) 张没动"
                    } else if flag.isSet {
                        summary = "XMP 已取消: 已写入 \(done) 个"
                    } else if unchangedCount > 0 {
                        let rewritten = writtenCount + mergedCount
                        summary = "XMP 完成: \(done) 个都已对上（重写 \(rewritten) 个，\(unchangedCount) 个本来就对、没动）"
                    } else {
                        summary = "XMP 完成: \(done) 个已写入原图目录"
                    }
                    for note in notes { summary += "；" + note }
                    self.progressText = summary
                    self.lastError = warning.isEmpty ? nil : warning
                } else {
                    // 名单只列前 3 个、多了写「等 N 个」（EC-08）；全名单写进日志。
                    let failedNames = FailureNames.list(failedIds, unit: "个")
                    AppLog.warning("delivery", "XMP 写入失败 \(failedIds.count) 个：" + failedIds.joined(separator: ", "))
                    // 逐个失败的原因（只读盘、没有权限、盘满了……）紧跟在个数后面（审查 D03）。
                    var message = "XMP: \(done) 个成功, \(failedIds.count) 个失败 (\(failedNames))" + reasonText
                    for note in notes { message += "；" + note }
                    if !warning.isEmpty { message += "；" + warning }
                    self.lastError = message
                }
            }
        }
    }

    /// 一张 sidecar 这次是怎么落的。
    private enum XMPWriteOutcome: Sendable {
        /// 我们自己的整份模板写进去了（新建的，或者原来是我们写的、内容变了）。
        case written
        /// 别的软件的 sidecar，只合并了星级 / 色标。
        case merged
        /// 这张的文件和分析时不是同一个（同名照片换过了），没写。
        case replaced
        /// 盘上已经是要写的这一份（自己的模板字节一样，或者合并出来和原来一样）：没写，文件时间不变。
        case unchanged
        /// 别的软件的 sidecar，读不全、合并不了：没碰。
        case preserved
        /// 写不进去；带给人看的原因（只读盘、没有权限、盘满了……，审查 D03）。
        case failed(String)

        /// 盘上现在是这次要的那一份（写了、合并了、本来就对）。
        var landed: Bool {
            switch self {
            case .written, .merged, .unchanged: return true
            case .preserved, .failed, .replaced: return false
            }
        }
    }

    /// 写一张（后台线程，纯文件 IO）。别人的 sidecar 只合并星级 / 色标，合并不了的不碰；自己的写整份模板。
    /// 要写的和盘上的字节一模一样就不写 ——「全部重写」也不白改几千个文件的修改时间（LR / C1 按它判「外部改过」）。
    nonisolated private static func writeSidecar(_ job: XMPJob) -> XMPWriteOutcome {
        let fm = FileManager.default
        if fm.fileExists(atPath: job.url.path) {
            // Lightroom 把调色参数、关键字、GPS 都存在同名 .xmp 里。别人的 sidecar 不能整份
            // 覆盖成我们这份只有星级的模板 = 整场调色报废；只合并星级 / 色标，合并不了的不碰。
            // 读不出来（权限、坏文件）也当别人的：以前读失败会落到下面整份覆盖。
            let existing = try? Data(contentsOf: job.url)
            if existing.map(XMPSidecar.isOwn) != true {
                guard let existing,
                      let data = XMPSidecar.merged(existing, rating: job.stars, label: job.label,
                                                   lastLabel: job.lastLabel) else {
                    return .preserved
                }
                if data == existing { return .unchanged }
                do {
                    try data.write(to: job.url, options: .atomic)
                } catch {
                    return .failed(Diagnostics.describeIO(error))
                }
                return .merged
            }
            if existing == Data(job.content.utf8) { return .unchanged }
        }
        do {
            try job.content.write(to: job.url, atomically: true, encoding: .utf8)
        } catch {
            return .failed(Diagnostics.describeIO(error))
        }
        return .written
    }

    /// 一张照片的 sidecar 要写什么：我们自己的整份模板，或者合并进别人 sidecar 的星级 / 色标。
    private struct XMPJob: Sendable {
        let id: String
        let url: URL
        let content: String
        let stars: Int
        let label: String?
        /// 上次写进这张的色标（没写过 / 可用 = nil；客户选中的是 Purple）。
        let lastLabel: String?
        /// Lightroom Classic 不读这种格式旁边的 .xmp（DNG、JPG……）：格式名，结尾提醒用；LR 读的 = nil。
        let lightroomBlind: String?
    }

    /// Standard xmp:Rating (-1 rejected, 1-5 stars) + xmp:Label color, readable by
    /// Lightroom/Bridge/Capture One.
    static func xmpContent(rating: Int, label labelName: String?, reason: String) -> String {
        let escaped = reason
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
        let label = labelName.map { "   <xmp:Label>\($0)</xmp:Label>\n" } ?? ""
        return """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="选片工具">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmp:Rating="\(rating)">
        \(label)   <dc:description xmlns:dc="http://purl.org/dc/elements/1.1/">
            <rdf:Alt>
             <rdf:li xml:lang="x-default">\(escaped)</rdf:li>
            </rdf:Alt>
           </dc:description>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
    }
}

extension Result where Success == Void, Failure == Never {
    enum ProcessOutcome {
        case success
        case failure(String)
        /// 用户点了取消 —— 不是错误，别报“服务在跑吗?”
        case cancelled
    }
}
