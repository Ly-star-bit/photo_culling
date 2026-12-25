import Foundation
import SwiftUI
import AppKit
import ImageIO

/// 水印页 → 拼图页：带过去的是原图 + 水印设置（拼图里实时画，换版式也不会被裁掉）。
/// ContentView 收到后交给 CollageHandoff.fromWatermark。
struct WatermarkCollageRequest: Equatable {
    enum Action: Equatable {
        /// 这些原图带进拼图排一版，每张加水印。
        case newCollage([URL])
        /// 只把设置套到当前拼图的某一层。
        case applyToCurrent(CollageMarkLayerKind)
    }

    var action: Action
    var config: WatermarkEngine.Config
    var signatureURL: URL?
    /// 水印页那张照片（转正后）的短边：像素边距按它折成比例。
    var refShort: Double
    var presetName: String?
    /// 连点两次同样的请求也要各算一次（onChange 只认变化）。
    var id = UUID()

    /// 照片转正后的短边；读不了用 4000（常见相机短边的量级）。
    static func refShort(of url: URL?) -> Double {
        guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let size = WatermarkEngine.uprightSize(of: source) else { return 4000 }
        return Double(max(1, min(size.width, size.height)))
    }
}

/// State for the 水印 tab: photo list, signature, live config, presets, and
/// the batch export pipeline. Rendering itself lives in WatermarkEngine.
@MainActor
final class WatermarkStore: ObservableObject {

    // MARK: - Published state

    @Published var photos: [URL] = [] { didSet { followShoot() } }
    @Published var selectedPhoto: URL?
    @Published var signatureURL: URL? { didSet { loadSignature(); schedulePreview(); scheduleSave() } }
    @Published var config = WatermarkEngine.Config() { didSet { schedulePreview(); scheduleSave() } }
    @Published var options = WatermarkEngine.ExportOptions() { didSet { scheduleSave() } }
    @Published var outputDir: URL? {
        didSet {
            scheduleSave()
            if !settingShootOutput { rememberOutput() }
        }
    }
    /// 导出目录按场次记（优化分析第二轮 15）：以前全局只记一个，给 B 客户导出默认进 A 客户的文件夹。场次 = 照片的
    /// 拍摄文件夹；没选过的场次默认它里面的「水印导出/」（分析时跳过）。新的在后，最多记 200 场。
    private var shootOutputs: [ShootOutput] = []
    struct ShootOutput: Codable, Equatable { var shoot: String; var output: String }
    /// 升级前全局记着的那个：原样留在 state.json（老版本照样读得到），新版里导成过一次就不再提。
    private var legacyOutputPath: String?
    private var legacyOutputRetired = false
    /// 现在的列表算在哪一场（列表里有它的照片就不换）；nil = 列表是空的。
    private var outputShoot: URL?
    /// 列表还空着时选的目录：下一场照片进来用它。
    private var pendingOutput: URL?
    private var settingShootOutput = false
    /// 批量页开着的那一场装着这张照片时返回它（AppModel 接上）；nil = 照片所在的文件夹往上推（同 ExportFolderGuard）。
    var sessionShoot: ((URL) -> URL?)?
    @Published private(set) var presets: [String: WatermarkEngine.Config] = [:]
    /// 预设里的导出设置（尺寸、锐化、质量、文件名……，优化分析 gap 复核补 2）：和 `presets` 同名一一对应，单独一个字典 ——
    /// `presets` 的样子不能变（拼图检视器「预设 ▸」、--collage 读 state.json 都按 [名字: Config] 用）。老预设没有这一项 =
    /// 套用时不动导出设置（以前的行为）；以后存的都带上。
    @Published private(set) var presetOptions: [String: WatermarkEngine.ExportOptions] = [:]

    @Published var previewImage: NSImage?
    /// 切换照片后、新预览渲染完成前为 true：旧图上盖一层转圈，而不是只在
    /// previewImage == nil 时才有反馈。
    @Published private(set) var previewStale = false
    /// 预览阶段发现的非错误提示（签名比画布还大之类），显示在预览区。
    @Published private(set) var previewHint: String?

    @Published private(set) var isExporting = false
    /// 导出进度（只属于导出）。
    @Published private(set) var progressText = ""
    @Published private(set) var progressFraction: Double?
    /// 导入/预设这类一次性通知，和导出进度分开：否则"已导入 3 张"会一直挂着。
    /// 下一次操作或几秒后自动清掉。
    @Published private(set) var notice: String?
    /// 一设上就记进状态栏提示的历史和持久日志（ErrorHistory，审查 D03）。
    @Published var lastError: String? { didSet { ErrorHistory.shared.record(lastError, source: .watermark) } }
    /// 「拼图 (N) →」/「套到当前拼图」发出的请求；ContentView 接住后置 nil。
    @Published var collageRequest: WatermarkCollageRequest?

    // MARK: - Private state

    private var signatureImage: CGImage?
    private var previewTask: Task<Void, Never>?
    /// 每次 schedulePreview 递增；合成结果回来时不是最新一代就丢弃。
    private var previewGeneration = 0
    private var noticeTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var terminateObserver: NSObjectProtocol?
    /// 有盘挂上时再读一遍开 app 时读不到的签名图。
    private var mountObserver: NSObjectProtocol?
    private var sourceObserver: NSObjectProtocol?
    /// 批量导出的取消开关：几百张全尺寸重编码要跑很久，选错输出目录时
    /// 之前只能干等或强退 app。
    private var exportCancelled = false
    private let stateDir: URL

    /// 预览底图缓存：1600px 正向解码 + 全尺寸宽 + EXIF 标签，按 URL 存；
    /// 解码与合成分开，滑块每 tick 只重跑合成。
    struct PreviewBase {
        let image: CGImage
        let fullWidth: Int
        let tags: WatermarkEngine.ExifTags
    }
    private var previewCache: [URL: PreviewBase] = [:]
    /// LRU 顺序：末尾最近用过。
    private var previewOrder: [URL] = []
    private let previewCacheLimit = 8
    /// 进行中的解码按 URL 合并：连点同一张不会起 N 个并发全解码。
    private var previewDecodes: [URL: Task<PreviewBase?, Never>] = [:]

    struct PersistState: Codable {
        var config = WatermarkEngine.Config()
        var options = WatermarkEngine.ExportOptions()
        var signaturePath: String?
        var outputPath: String?
        var presets: [String: WatermarkEngine.Config] = [:]
        /// 预设带的导出设置（键 = 预设名）。单独一个键：老版本读新文件照样读得出 presets（只是不认这一项）。
        var presetOptions: [String: WatermarkEngine.ExportOptions] = [:]
        /// 按场次记的导出目录；`outputPath` 只是升级前的那个全局值。
        var shootOutputs: [ShootOutput]?
        var outputPathRetired: Bool?

        init(config: WatermarkEngine.Config, options: WatermarkEngine.ExportOptions,
             signaturePath: String?, outputPath: String?, presets: [String: WatermarkEngine.Config],
             presetOptions: [String: WatermarkEngine.ExportOptions] = [:],
             shootOutputs: [ShootOutput]? = nil, outputPathRetired: Bool? = nil) {
            self.shootOutputs = shootOutputs
            self.outputPathRetired = outputPathRetired
            self.config = config
            self.options = options
            self.signaturePath = signaturePath
            self.outputPath = outputPath
            self.presets = presets
            self.presetOptions = presetOptions
        }

        /// 逐字段容错：任何一个字段坏了只丢它自己，预设不会跟着全没。
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            config = (try? c.decodeIfPresent(WatermarkEngine.Config.self, forKey: .config)) ?? nil ?? config
            options = (try? c.decodeIfPresent(WatermarkEngine.ExportOptions.self, forKey: .options)) ?? nil ?? options
            signaturePath = (try? c.decodeIfPresent(String.self, forKey: .signaturePath)) ?? nil
            outputPath = (try? c.decodeIfPresent(String.self, forKey: .outputPath)) ?? nil
            presets = (try? c.decodeIfPresent([String: WatermarkEngine.Config].self, forKey: .presets)) ?? nil ?? presets
            presetOptions = (try? c.decodeIfPresent([String: WatermarkEngine.ExportOptions].self, forKey: .presetOptions))
                ?? nil ?? presetOptions
            shootOutputs = (try? c.decodeIfPresent([ShootOutput].self, forKey: .shootOutputs)) ?? nil
            outputPathRetired = (try? c.decodeIfPresent(Bool.self, forKey: .outputPathRetired)) ?? nil
        }
    }

    init(dataDir: URL) {
        stateDir = dataDir.appendingPathComponent("watermark")
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        loadState()
        // 退出时把 1 秒防抖里还没落盘的状态写掉；必须同步，app 随后就退了。
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushSave() }
        }
        mountObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadSignatureIfNeeded() }
        }
        // 原图被覆盖保存过（SourceRefresh）：这几张缓着的预览底图作废。
        sourceObserver = NotificationCenter.default.addObserver(
            forName: .sourcesReplaced, object: nil, queue: .main
        ) { [weak self] note in
            let paths = Set(note.userInfo?["paths"] as? [String] ?? [])
            MainActor.assumeIsolated {
                guard let self else { return }
                let gone = self.previewCache.keys.filter { paths.contains($0.path) }
                guard !gone.isEmpty else { return }
                gone.forEach(self.evictPreview)
                if let selected = self.selectedPhoto, gone.contains(selected) { self.schedulePreview() }
            }
        }
    }

    // MARK: - 派生状态

    /// 有没有任何会画到图上的东西。导出按钮的禁用条件和 exportAll 的守卫用同一个。
    var hasWatermarkContent: Bool {
        (config.signatureEnabled && signatureImage != nil) || config.exifText.enabled || config.frame.enabled
    }

    /// nil = 可以导出；否则是按钮 tooltip 里说明的原因。
    var exportBlockedReason: String? {
        if isExporting { return "正在导出" }
        if photos.isEmpty { return "先导入照片" }
        if outputDir == nil { return "先选择输出目录" }
        if let reason = signatureUnavailableReason { return reason }
        if !hasWatermarkContent { return "没有任何水印内容 — 选签名图或启用文字/相框" }
        return nil
    }

    var canExport: Bool { exportBlockedReason == nil }

    /// 「批量导出」还差的几样，一样一句，全列（优化分析 UX-10）：以前只在按钮的悬停提示里、一次只报第一样，补了一样还是灰的。
    /// 状态栏常驻显示；空 = 不差（正在导出也是空：那时按钮灰着是因为在导）。
    var exportMissing: [String] {
        guard !isExporting else { return [] }
        var missing: [String] = []
        if photos.isEmpty { missing.append("导入照片") }
        if outputDir == nil { missing.append("选输出目录") }
        if signatureUnavailable {
            missing.append("签名图读不到「\(signatureURL?.lastPathComponent ?? "")」（挂上盘、换一张，或关掉「签名图水印」）")
        } else if !hasWatermarkContent {
            // 「签名图水印」默认勾着，可没选 PNG 不算有内容 —— 这一样最不好猜（UX-10）。
            if needsSignatureFile {
                missing.append(signatureURL == nil ? "选一张签名 PNG（或开 EXIF 文字 / 相框）"
                               : "签名图读不出来，换一张 PNG（或开 EXIF 文字 / 相框）")
            } else {
                missing.append("水印内容（签名图、EXIF 文字、相框至少开一样）")
            }
        }
        return missing
    }

    /// 签名图水印开着、签名图没选（或读不出来）、别的水印也没开，或者选过的那张现在读不到：导出就差这一样，
    /// 「选择 PNG 签名…」按钮描一圈提醒色（UX-10）。
    var needsSignatureFile: Bool {
        config.signatureEnabled && signatureImage == nil && (signatureURL != nil || !hasWatermarkContent)
    }

    /// 签名图水印开着、选过签名，现在却读不到（外置盘没挂上、文件挪走了、坏了）：批量导出拦下 —— 照常导的话，
    /// 开着 EXIF 文字 / 相框时会悄悄出一批没签名的交付件。
    var signatureUnavailable: Bool { config.signatureEnabled && signatureURL != nil && signatureImage == nil }

    var signatureUnavailableReason: String? {
        guard signatureUnavailable, let url = signatureURL else { return nil }
        let why = FileManager.default.fileExists(atPath: url.path)
            ? "读不出来（文件坏了，或者没有权限）" : "读不到（放它的盘没挂上，或者文件挪走、改名了）"
        return "签名图「\(url.lastPathComponent)」\(why)：挂上盘、重新选一张，或者把「签名图水印」关掉"
    }

    /// 当前参数与哪个预设完全一致（有就打勾）。带导出设置的预设要水印参数和导出设置都一样（以前只比水印参数：两个只差
    /// 导出尺寸的预设在它眼里是同一个，勾永远打在名字排前面的那个上）；老预设没带导出设置的只比水印参数。
    var activePresetName: String? {
        Self.presetName(matching: config, options: options, in: presets, presetOptions: presetOptions)
    }

    /// 只比水印参数（拼图那边只用水印参数，--collage 读 state.json 时用它）。
    static func presetName(matching config: WatermarkEngine.Config,
                           in presets: [String: WatermarkEngine.Config]) -> String? {
        presets.keys.sorted().first { presets[$0] == config }
    }

    static func presetName(matching config: WatermarkEngine.Config, options: WatermarkEngine.ExportOptions,
                           in presets: [String: WatermarkEngine.Config],
                           presetOptions: [String: WatermarkEngine.ExportOptions]) -> String? {
        presets.keys.sorted().first { name in
            presets[name] == config && (presetOptions[name].map { $0 == options } ?? true)
        }
    }

    /// 预设那一行的小字：带了导出设置就写尺寸（「小红书 3:4」「原尺寸」），老预设写「不含导出设置」。
    func presetSummary(_ name: String) -> String {
        guard let opts = presetOptions[name] else { return "不含导出设置" }
        return Self.sizeLabel(opts.sizeValue)
    }

    /// 尺寸的说法：规格表里有的用表里的名字（去掉括号里的那截），自定义的写「长边 3000」「短边 1200」「1000×1000 以内」。
    nonisolated static func sizeLabel(_ size: DeliverySize) -> String {
        if let preset = DeliverySize.presets.first(where: { $0.size == size }) {
            return preset.label.components(separatedBy: "（").first ?? preset.label
        }
        switch size {
        case .original: return "原尺寸"
        case .long(let n): return "长边 \(n)"
        case .short(let n): return "短边 \(n)"
        case .box(let w, let h): return "\(w)×\(h) 以内"
        }
    }

    /// 能不能带进拼图：拼图只收签名和文字（相框、画布比例会改画布尺寸，进不了）。
    var canSendToCollage: Bool {
        (config.signatureEnabled && signatureImage != nil) || config.exifText.enabled
    }

    /// 带不进拼图的原因（按钮 tooltip）；nil = 能带。
    var collageBlockedReason: String? {
        guard !canSendToCollage else { return nil }
        if let reason = signatureUnavailableReason { return reason }
        if config.frame.enabled || config.canvasRatio.enabled {
            return "相框 / 画布比例进不了拼图（只在水印页单张导出时生效）—— 开签名或文字再带过去"
        }
        return "没有签名也没有文字 — 选签名图或启用文字"
    }

    // MARK: - 导出目录按场次记

    private func shoot(of photo: URL) -> URL {
        (sessionShoot?(photo) ?? ExportFolderGuard.photoShootRoot(photo.deletingLastPathComponent())).standardizedFileURL
    }

    private func remembered(_ shoot: URL) -> URL? {
        shootOutputs.last { $0.shoot == shoot.path }.map { URL(fileURLWithPath: $0.output) }
    }

    private func remember(_ shoot: URL, _ dir: URL) {
        shootOutputs.removeAll { $0.shoot == shoot.path }
        shootOutputs.append(ShootOutput(shoot: shoot.path, output: dir.path))
        if shootOutputs.count > 200 { shootOutputs.removeFirst(shootOutputs.count - 200) }
        scheduleSave()
    }

    /// 人选了输出目录（面板、「改用 水印导出/」、命令行）：记在现在这一场上；列表还空着就留给下一场。
    private func rememberOutput() {
        guard let outputShoot else {
            pendingOutput = outputDir
            return
        }
        if let outputDir { remember(outputShoot, outputDir) }
    }

    /// 列表换了场次：这一场选过的照旧，没选过的用自己的默认「水印导出/」（默认目录在存储卡上就留空，让人选）。
    /// 升级前全局记着的那个本来就在这一场里面时接着用它。
    private func followShoot() {
        guard !photos.isEmpty else {
            outputShoot = nil
            return
        }
        if let current = outputShoot, photos.contains(where: { shoot(of: $0).path == current.path }) { return }
        let next = shoot(of: photos[0])
        outputShoot = next
        if let chosen = pendingOutput {
            pendingOutput = nil
            remember(next, chosen)
            return
        }
        let fallback = next.appendingPathComponent(ExportFolderGuard.watermarkSubfolder)
        let inShoot = legacyOutputPath.flatMap {
            ExportFolderGuard.isInside($0, next) ? URL(fileURLWithPath: $0) : nil
        }
        settingShootOutput = true
        outputDir = remembered(next) ?? inShoot ?? (cardRefusal?(fallback) == nil ? fallback : nil)
        settingShootOutput = false
    }

    /// 升级前全局记着的导出目录：这一场还没选过、现在又不是导到那儿，状态栏提一句，免得找不到以前导的东西。
    var legacyOutputHint: URL? {
        guard !legacyOutputRetired, let outputShoot, remembered(outputShoot) == nil, let legacy = legacyOutputPath,
              legacy != outputDir?.path, FileManager.default.fileExists(atPath: legacy) else { return nil }
        return URL(fileURLWithPath: legacy)
    }

    /// 导成过一次：这一场记下用的目录，升级前那个目录的过渡到此为止。
    private func settleOutput(_ shoot: URL?, _ dir: URL) {
        if let shoot, remembered(shoot) == nil { remember(shoot, dir) }
        guard !legacyOutputRetired, legacyOutputPath != nil else { return }
        legacyOutputRetired = true
        scheduleSave()
    }

    // MARK: - 照片导入

    /// RAW 也收：解码走 ImageIO（导出流程本来就支持），漏掉它们会让"导入选片
    /// 结果"在纯 RAW 拍摄上一张都导不进来，而按钮还写着"(57)"。
    static let inputExtensions: Set<String> = ImageLoader.imageExtensions

    func addPhotos(_ urls: [URL]) {
        var incoming: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                // 文件夹整个拖进来：收下里面所有支持的图
                if let contents = try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for file in contents.sorted(by: { $0.path < $1.path })
                    where Self.inputExtensions.contains(file.pathExtension.lowercased()) {
                        incoming.append(file)
                    }
                }
            } else if Self.inputExtensions.contains(url.pathExtension.lowercased()) {
                incoming.append(url)
            }
        }
        // 同名 RAW+JPG 只留 JPG（列表里已有的也算），已经在列表里的不重复收（WatermarkImportPairing.swift）。
        let merge = WatermarkImportPairing.merge(existing: photos, incoming: incoming)
        if merge.photos != photos { photos = merge.photos }
        for (old, new) in merge.replaced {
            evictPreview(old)
            if selectedPhoto == old {
                selectedPhoto = new
                previewStale = true
                schedulePreview()
            }
        }
        if selectedPhoto == nil, let first = photos.first {
            selectedPhoto = first
            schedulePreview()
        }
        if merge.added > 0 || !merge.replaced.isEmpty { lastError = nil }
        var notes = [WatermarkImportPairing.notice(for: merge, requested: !urls.isEmpty)].compactMap { $0 }
        if let outputShoot, let outputDir, merge.added > 0,
           photos.contains(where: { shoot(of: $0).path != outputShoot.path }) {
            notes.append("列表里不止一场的照片，这一批都导到 \(outputDir.path)")
        }
        if !notes.isEmpty { setNotice(notes.joined(separator: "；")) }
    }

    /// 与选片流程打通：把当前批次的精选(+可用)直接拉进来加水印。
    /// RAW 用配对的 JPEG 解码路径 — 水印输出永远是 JPEG。
    func importFromBatch(_ batchStore: BatchStore, includeUsable: Bool) {
        addPhotos(Self.batchPhotos(batchStore, includeUsable ? .picksAndUsable : .picks))
    }

    /// 「导入选片结果」菜单的三项（审查 F19，照拼图托盘「带照片」的菜单）。
    enum BatchPick {
        case picks, picksAndUsable
        /// 批量页「导入客户选择」导进来的（紫心）：不看判决，客户选中的废片也带。
        case clientPicks
    }

    /// 「导入选片结果 › 客户选中 (N)」：客户在确认表上点的那些，直接拉进来加水印交付。
    func importClientPicks(_ batchStore: BatchStore) {
        addPhotos(Self.batchPhotos(batchStore, .clientPicks))
    }

    /// 菜单里那一项要带的照片（批量页的顺序；RAW+JPG 用配对的 JPG 解码路径，只有 RAW 的就是 RAW）。
    static func batchPhotos(_ batchStore: BatchStore, _ which: BatchPick) -> [URL] {
        let chosen = batchStore.items.filter { item in
            switch which {
            case .picks: return item.verdict == .pick
            case .picksAndUsable: return item.verdict == .pick || item.verdict == .usable
            case .clientPicks: return batchStore.clientPicks.contains(item.id)
            }
        }
        return chosen.map { URL(fileURLWithPath: $0.decodePath) }
    }

    func removePhoto(_ url: URL) {
        guard let index = photos.firstIndex(of: url) else { return }
        photos.remove(at: index)
        evictPreview(url)
        clearNotice()
        if selectedPhoto == url {
            // 删掉选中的那张：选中它原来位置上的下一张，方便连按 Delete 清理。
            selectedPhoto = photos.isEmpty ? nil : photos[min(index, photos.count - 1)]
            previewStale = selectedPhoto != nil
            schedulePreview()
        }
    }

    func clearPhotos() {
        previewTask?.cancel()
        previewGeneration += 1
        photos.removeAll()
        previewCache.removeAll()
        previewOrder.removeAll()
        selectedPhoto = nil
        previewImage = nil
        previewStale = false
        previewHint = nil
        clearNotice()
    }

    // MARK: - 签名图

    private func loadSignature() {
        signatureImage = signatureURL.flatMap { url in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
    }

    /// 上次读不到的签名图再读一遍，这回读到了返回 true。不发 objectWillChange：确认表菜单画视图时也走到这里。
    @discardableResult
    private func retrySignature() -> Bool {
        guard signatureImage == nil, signatureURL != nil else { return false }
        loadSignature()
        return signatureImage != nil
    }

    /// 水印页出现、有盘挂上时：签名图能读到了就接上，预览跟着重画。
    func reloadSignatureIfNeeded() {
        guard retrySignature() else { return }
        objectWillChange.send()
        if let reason = lastError, reason.hasPrefix("签名图「") { lastError = nil }
        schedulePreview()
    }

    // MARK: - 实时预览

    func selectPhoto(_ url: URL) {
        guard url != selectedPhoto else { return }
        selectedPhoto = url
        previewStale = true
        schedulePreview()
    }

    /// Debounced re-render: sliders fire continuously; only the settled value
    /// costs a compose. Preview decodes at 1600px and pixel-unit params scale by
    /// preview/full width so WYSIWYG holds against the full-res export.
    ///
    /// 解码（慢，按 URL 缓存 + 合并进行中的请求）和合成（快）分开；结果回来时
    /// 既要是最新一代、也要仍是当前选中的那张，否则丢弃。
    func schedulePreview() {
        previewTask?.cancel()
        previewGeneration += 1
        let generation = previewGeneration
        guard let url = selectedPhoto else {
            previewImage = nil
            previewStale = false
            previewHint = nil
            return
        }
        let cfg = config
        let sig = signatureImage
        previewTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            guard let base = await self.previewBase(for: url) else {
                if self.previewGeneration == generation, self.selectedPhoto == url {
                    self.previewImage = nil
                    self.previewStale = false
                    self.lastError = "无法解码「\(url.lastPathComponent)」"
                }
                return
            }
            guard !Task.isCancelled, self.previewGeneration == generation, self.selectedPhoto == url else { return }
            let scale = CGFloat(base.image.width) / CGFloat(base.fullWidth)
            let composition = await Task.detached(priority: .userInitiated) {
                WatermarkEngine.compose(base: base.image, signature: sig, config: cfg, tags: base.tags, scale: scale)
            }.value
            guard !Task.isCancelled, self.previewGeneration == generation, self.selectedPhoto == url,
                  let composition else { return }
            self.previewImage = NSImage(cgImage: composition.image,
                                        size: NSSize(width: composition.image.width, height: composition.image.height))
            self.previewStale = false
            self.previewHint = composition.signatureSkipped
                ? "签名图比画布还大，已跳过 — 调小「大小」比例" : nil
        }
    }

    /// 缓存命中直接返回；否则复用进行中的解码，或者新起一个。
    private func previewBase(for url: URL) async -> PreviewBase? {
        if let cached = previewCache[url] {
            touchPreview(url)
            return cached
        }
        if let inflight = previewDecodes[url] {
            return await inflight.value
        }
        let task = Task.detached(priority: .userInitiated) { () -> PreviewBase? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let decoded = WatermarkEngine.decodeUpright(src, url: url, maxPixel: 1600) else { return nil }
            return PreviewBase(image: decoded.image, fullWidth: decoded.fullWidth,
                               tags: WatermarkEngine.ExifTags(source: src))
        }
        previewDecodes[url] = task
        let result = await task.value
        previewDecodes.removeValue(forKey: url)
        if let result, photos.contains(url) {
            previewCache[url] = result
            touchPreview(url)
            while previewOrder.count > previewCacheLimit, let oldest = previewOrder.first {
                evictPreview(oldest)
            }
        }
        return result
    }

    private func touchPreview(_ url: URL) {
        previewOrder.removeAll { $0 == url }
        previewOrder.append(url)
    }

    private func evictPreview(_ url: URL) {
        previewCache.removeValue(forKey: url)
        previewOrder.removeAll { $0 == url }
    }

    // MARK: - 批量导出

    /// 第 `index` 张（从 1 数）按文件名模板出来的名字（不带扩展名）。{日期}{相机}{星级} 要开文件读，
    /// 模板里用到了才读。旧设置的「原名 + 后缀」就是模板 `{原名}_wm`，名字和以前逐字一样。
    nonisolated static func outputName(for src: URL, index: Int, template: String) -> String {
        var fields = DeliveryNaming.Fields(original: src.deletingPathExtension().lastPathComponent, index: index)
        if DeliveryNaming.uses(template, "日期") || DeliveryNaming.uses(template, "相机") {
            let tags = WatermarkEngine.ExifTags(source: CGImageSourceCreateWithURL(src as CFURL, nil))
            fields.camera = tags.values["model"]
            fields.date = tags.values["datetime"].flatMap(Self.exifDate)
        }
        if DeliveryNaming.uses(template, "星级") { fields.stars = DeliveryNaming.fileRating(src) }
        return DeliveryNaming.render(template, fields)
    }

    private nonisolated static func exifDate(_ text: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.date(from: text)
    }

    /// 文件名框旁边的预览：第一张导出来叫什么。
    var namePreview: String {
        guard let first = photos.first else { return "（先导入照片）" }
        return Self.outputName(for: first, index: 1, template: options.nameTemplate) + ".jpg"
    }

    /// 导出写完（含取消前已经写出的）：输出目录、[(写出去的文件, 原图)]，按导出顺序。批量页接上以后记进当前场次的
    /// 交付对照（DeliveryLedger.swift 的 recordDeliveries），返回记没记下；没接 = 不记。
    var onDelivered: (@MainActor (URL, [(file: URL, source: URL)]) async -> DeliveryLedger.Outcome)?
    /// 上一次导出记交付对照的结果（nil = 一张都没写出去、或者没接批量页）。没记进去的那一句也并进 lastError，
    /// 水印页的状态栏看得到（批量页的 lastError 在别的页面上，还会被切场次清掉）。无头 --watermark-batch 按它分「没对上」和「写失败」。
    private(set) var lastDelivery: DeliveryLedger.Outcome?
    /// 上一次导出开了几路、按哪一档定的（DeliveryConcurrency.Plan.label，PP-01；无头 --watermark-batch 打印）。
    private(set) var lastConcurrency: String?

    /// 输出目录在拍摄文件夹里面被拦下时（审查 S11，ExportFolderGuard）：那句提示、建议改用的「<拍摄文件夹>/水印导出/」
    /// （分析时跳过）、是不是点导出时拦下的（是的话「导出到 水印导出/」点了接着导）。状态栏只在 lastError 还是这一句时
    /// 显示那个按钮（提示被关掉、换成别的就不显示）。
    struct FolderRefusal: Equatable {
        let message: String
        let safeFolder: URL
        let export: Bool
    }
    @Published private(set) var folderRefusal: FolderRefusal?

    /// 批量页这一场开在存储卡上时（审查 S07），目录在卡上就给那一句（AppModel.make、无头 --watermark-batch 接
    /// BatchStore.cardDestinationRefusal）；nil = 照常导。没接 = 不查。
    var cardRefusal: (@MainActor (URL) -> String?)?
    /// 上一次因为在卡上拦下时写进 lastError 的那句：换成了别的目录时收掉（和 folderRefusal 那句一样）。
    private var cardRefusalShown: String?

    /// 目录在卡上：拦下（lastError，不给「导出到 / 改用 水印导出/」—— 拍摄文件夹在卡上，它也在卡上），返回 true。
    private func refuseOnCard(_ folder: URL) -> Bool {
        guard let why = cardRefusal?(folder) else { return false }
        folderRefusal = nil
        lastError = why
        cardRefusalShown = why
        return true
    }

    /// 输出目录落在拍摄文件夹里面、会被分析扫到：拦下（lastError + folderRefusal），返回 true。拍摄文件夹 = 批量页开着的
    /// 那一场（`shootDir`）+ 每张照片所在的文件夹（水印页的照片能从任意文件夹导入）。
    private func refuseInsideShoot(_ folder: URL, shootDir: URL?, export: Bool) -> Bool {
        let shoots = ExportFolderGuard.watermarkShoots(batch: shootDir, photos: photos)
        guard let hit = ExportFolderGuard.blockingShoot(folder, among: shoots) else { return false }
        let safe = hit.appendingPathComponent(ExportFolderGuard.watermarkSubfolder)
        // 建议的「水印导出/」在卡上：不建议（按钮不出来），说卡上不写
        if refuseOnCard(safe) { return true }
        let message = ExportFolderGuard.refusal(shoot: hit, what: "水印副本",
                                                fix: "用「导出到 \(ExportFolderGuard.watermarkSubfolder)/」")
        lastError = message
        folderRefusal = FolderRefusal(message: message, safeFolder: safe, export: export)
        return true
    }

    /// 顶栏「输出目录...」面板选完（WatermarkView.pickOutputDir）：在拍摄文件夹里面就不换（原来的目录不动），说清楚为什么、
    /// 给「改用 水印导出/」；在最近哪一场的拍摄文件夹里只提醒。`shootDir` = batchStore.photoDir，`sessions` = 最近场次。
    func chooseOutputDir(_ url: URL, shootDir: URL?, sessions: [BatchStore.SessionEntry]) {
        if let old = folderRefusal, lastError == old.message { lastError = nil }
        if let old = cardRefusalShown, lastError == old { lastError = nil }
        folderRefusal = nil
        cardRefusalShown = nil
        // 卡上一场选到卡上（审查 S07）：不换
        if refuseOnCard(url) { return }
        if refuseInsideShoot(url, shootDir: shootDir, export: false) { return }
        outputDir = url
        if let note = ExportFolderGuard.sessionReminder(url, sessions: sessions, what: "水印副本") { setNotice(note) }
    }

    /// 状态栏「导出到 水印导出/」：输出目录换成拦下时建议的「<拍摄文件夹>/水印导出/」，是点导出时拦下的就接着导。
    func useSafeOutputDir(shootDir: URL?, sessions: [BatchStore.SessionEntry]) {
        guard let refusal = folderRefusal else { return }
        // 拦下以后批量页换到了卡上的一场、建议的目录在卡上（审查 S07）：不换过去
        if refuseOnCard(refusal.safeFolder) { return }
        folderRefusal = nil
        if lastError == refusal.message { lastError = nil }
        outputDir = refusal.safeFolder
        if refusal.export { exportAll(shootDir: shootDir, sessions: sessions) }
    }

    /// 「批量导出」。`shootDir` = 批量页开着的那一场（WatermarkView 传 batchStore.photoDir，无头 --watermark-batch 传它的
    /// 批量页），`sessions` = 批量页的最近场次：输出目录在拍摄文件夹里面就不导（见 refuseInsideShoot），只在最近哪一场里提醒。
    func exportAll(shootDir: URL?, sessions: [BatchStore.SessionEntry]) {
        guard !isExporting, !photos.isEmpty else { return }
        guard let outputDir else {
            lastError = "先选择输出目录"
            return
        }
        retrySignature()
        if let reason = signatureUnavailableReason {
            lastError = reason
            return
        }
        guard hasWatermarkContent else {
            lastError = "没有任何水印内容 — 选签名图或启用文字/相框"
            return
        }
        folderRefusal = nil
        // 批量页这一场开在存储卡上、输出目录也在卡上（审查 S07）：建目录之前就拦，卡上的东西一个不动
        if refuseOnCard(outputDir) { return }
        if refuseInsideShoot(outputDir, shootDir: shootDir, export: true) { return }
        let folderReminder = ExportFolderGuard.sessionReminder(outputDir, sessions: sessions, what: "水印副本")
        // 目标文件名在批次内去重：a.jpg + a.png、或两个子文件夹里的同名照片会算出
        // 同一个 dest，先写的那张被后写的顶掉，而两张都报"成功"。APFS 默认大小写
        // 不敏感，所以按小写路径去重。输出目录里已经有的也不覆盖（和拼图导出一样加 -2、-3……）：
        // 交付后修了几张再导一次到客户文件夹、或者两套预设用了同一个后缀，旧文件以前被悄悄换掉。
        let template = options.nameTemplate
        let names = photos.enumerated().map { Self.outputName(for: $0.element, index: $0.offset + 1, template: template) }
        let plan = DeliveryNaming.plan(names, in: outputDir, overwrite: false)
        let jobs = Array(zip(photos, plan.dests)).map { (src: $0.0, dest: $0.1) }
        let renamed = plan.renamed
        // 文件名就是 {原名} + 输出目录就是照片原目录 = 原片会被覆盖。引擎里也有兜底守卫，
        // 但那只会报"失败"；在这里拦下才能说清为什么。
        if let clash = jobs.first(where: { WatermarkEngine.isSameFile($0.src, $0.dest) }) {
            lastError = "输出会覆盖原片「\(clash.src.lastPathComponent)」—— 文件名模板里加个后缀（如 {原名}_wm），或换一个输出目录"
            return
        }
        do {
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        } catch {
            lastError = "无法创建输出目录: \(error.localizedDescription)"
            return
        }

        isExporting = true
        exportCancelled = false
        lastError = nil
        lastDelivery = nil
        clearNotice()
        if let folderReminder { setNotice(folderReminder) }
        progressText = "导出 0/\(jobs.count)..."
        progressFraction = 0
        let sig = signatureImage
        let cfg = config
        let opts = options
        let total = jobs.count
        let renamedCount = renamed
        let shoot = outputShoot

        Task.detached { [weak self] in
            // 路数按这一批走哪条路、每路要多少内存定（优化分析 PP-01，见 DeliveryConcurrency）：原尺寸要整幅解，
            // 按物理内存封顶、最多核数 − 2；缩到原图一半以内的、RAW 照旧 4 路。
            let plan = DeliveryConcurrency.watermark(sources: jobs.map(\.src), config: cfg, options: opts)
            let workers = plan.workers
            AppLog.info("delivery", "水印导出 \(total) 张：并发 \(plan.label)")
            await MainActor.run { [weak self] in self?.lastConcurrency = plan.label }
            var failures: [(index: Int, name: String, reason: String)] = []
            var overLimit: [String] = []
            /// 写出去了的（含压不到上限的）在 jobs 里的位置：收尾时记交付对照。
            var written: [Int] = []
            var done = 0
            var iterator = jobs.enumerated().makeIterator()
            await withTaskGroup(of: (Int, String, String?, Bool).self) { group in
                func addNext() {
                    guard let (index, job) = iterator.next() else { return }
                    group.addTask {
                        do {
                            try WatermarkEngine.export(source: job.src, to: job.dest, signature: sig,
                                                       config: cfg, options: opts)
                            return (index, job.src.lastPathComponent, nil, false)
                        } catch WatermarkEngine.ExportError.overLimit {
                            // 写出去了，只是压不到上限：不算失败，收尾时点名。
                            return (index, job.src.lastPathComponent, nil, true)
                        } catch {
                            return (index, job.src.lastPathComponent, error.localizedDescription, false)
                        }
                    }
                }
                for _ in 0..<workers { addNext() }
                // 取消后不再排新的，但把已经在跑的等完再收尾：这样 done 就是
                // 真实写出的张数，而不是 break 时丢掉在途结果的近似值。
                for await (index, name, failure, over) in group {
                    if let failure { failures.append((index, name, failure)) } else { written.append(index) }
                    if over { overLimit.append(name) }
                    done += 1
                    let doneNow = done
                    let firstFailure = failures.first
                    let stop = await MainActor.run { [weak self] () -> Bool in
                        guard let self else { return true }
                        self.progressFraction = Double(doneNow) / Double(total)
                        if !self.exportCancelled {
                            self.progressText = "导出 \(doneNow)/\(total)..."
                        }
                        if let firstFailure, self.lastError == nil {
                            self.lastError = "导出失败「\(firstFailure.name)」: \(firstFailure.reason)"
                        }
                        return self.exportCancelled
                    }
                    if !stop { addNext() }
                }
            }
            // 按导出顺序（几路谁先失败不一定，状态栏那句每次一样）；全名单写进日志（EC-08，和导出 JPG 一样）。
            let failed = failures.sorted { $0.index < $1.index }
            if !failed.isEmpty {
                let all = failed.map { "\($0.name)（\($0.reason)）" }
                AppLog.warning("delivery", "水印导出失败 \(failed.count) 张 → \(outputDir.path)：" + all.joined(separator: ", "))
            }
            let completed = done
            let overNames = overLimit
            let delivered = written.sorted().map { (file: jobs[$0].dest, source: jobs[$0].src) }
            // 取消按写文件那段算：下面记交付对照那一下文件都已经写完了，这时点「取消」不该报成「导出已取消」。
            let cancelled = await MainActor.run { [weak self] in self?.exportCancelled ?? false }
            // 记交付对照在收尾之前（还算「在导」，等它记完再报完成）：比对要 stat 这一场的照片，批量页放到后台做，
            // 主线程不等它（场次在掉线的网络盘上时以前会转彩球）。
            let ledger: DeliveryLedger.Outcome? = delivered.isEmpty ? nil : await Task { @MainActor [weak self] in
                await self?.onDelivered?(outputDir, delivered)
            }.value
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.progressFraction = nil
                self.isExporting = false
                self.exportCancelled = false
                self.lastDelivery = ledger
                let succeeded = completed - failed.count
                if cancelled {
                    // 已经写出的文件保留（撤销它们比留着更意外）。
                    self.progressText = "导出已取消 (已写出 \(succeeded)/\(total) 张，保留在输出目录)"
                } else if failed.isEmpty {
                    let kept = renamedCount > 0 ? "（\(renamedCount) 张目标里已有同名，另存为 -2、-3…，旧文件没动）" : ""
                    self.progressText = "导出完成: \(total) 张 → \(outputDir.lastPathComponent)" + kept
                    if !overNames.isEmpty {
                        self.lastError = DeliveryEncoder.overLimitNote(overNames, maxMB: opts.maxMB)
                    }
                    self.settleOutput(shoot, outputDir)
                    AppRuntime.revealInFinder([outputDir])
                } else {
                    self.progressText = "导出结束: \(succeeded) 成功, \(failed.count) 失败"
                    // 前 3 张、多了写「等 N 张」（EC-08：以前写「…」，和导出 JPG / XMP / 高 ISO 两种写法混着）。
                    let names = FailureNames.list(failed.map(\.name), unit: "张")
                    self.lastError = "\(failed.count) 张导出失败 (\(names)) — 首个原因: \(failed[0].reason)"
                }
                if case .failed(let why)? = ledger { self.lastError = (self.lastError.map { $0 + "；" } ?? "") + why }
            }
        }
    }

    func cancelExport() {
        guard isExporting, !exportCancelled else { return }
        exportCancelled = true
        progressText = "正在取消导出..."
    }

    // MARK: - 带进拼图

    /// 组装请求交给拼图页：设置照当前的拍快照（之后改水印页不影响已带过去的）；refShort 按当前选中
    /// （没有就第一张）照片的短边，像素边距折成比例后在拼图里每格成比例。
    func requestCollage(_ action: WatermarkCollageRequest.Action) {
        guard canSendToCollage else {
            lastError = collageBlockedReason
            return
        }
        collageRequest = makeCollageRequest(action)
    }

    /// 只拍快照、不发出去：拼图检视器「用水印页的设置」「预设 ▸」直接拿它套到当前拼图。`preset` = 用这个
    /// 预设的设置（签名图还是水印页现在这张）；nil = 当前设置。签名开着就带上（读不到时拼图那边会说「签名图读不了」，
    /// 不会悄悄只带文字）。
    func makeCollageRequest(_ action: WatermarkCollageRequest.Action,
                            preset: String? = nil) -> WatermarkCollageRequest {
        let presetConfig = preset.flatMap { presets[$0] }
        let cfg = presetConfig ?? config
        // 拼图只用水印参数：认预设名也只比水印参数（预设带的导出设置和拼图无关，和 --collage 读 state.json 时一样）。
        return WatermarkCollageRequest(
            action: action, config: cfg,
            signatureURL: cfg.signatureEnabled ? signatureURL : nil,
            refShort: WatermarkCollageRequest.refShort(of: selectedPhoto ?? photos.first),
            presetName: presetConfig != nil ? preset : Self.presetName(matching: config, in: presets))
    }

    /// 水印页现在有没有读得出的签名图（拼图检视器「用水印页的签名」用）。
    var hasSignature: Bool { signatureImage != nil }

    /// 选片确认表「带水印（用水印页的签名）」拍的只读快照：现在的设置 + 读出来的签名图，裁成确认表的角标
    /// （ProofWatermark.make）。主线程取好交给后台画；nil = 签名、文字都没开，或者签名开着却读不到（宁可不导，也不
    /// 发一张只有文字、没签名的）。不改水印页任何东西。
    func proofWatermark() -> ProofWatermark? {
        retrySignature()
        guard !signatureUnavailable else { return nil }
        return ProofWatermark.make(config: config, signature: signatureImage)
    }

    // MARK: - 预设

    /// 存成预设：水印参数 + 导出设置（尺寸、锐化、质量、体积上限、去 GPS、文件名）。签名图文件、输出目录不在预设里。
    func savePreset(named name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        presets[name] = config
        presetOptions[name] = options
        lastError = nil
        setNotice("预设「\(name)」已保存（含导出设置：\(Self.sizeLabel(options.sizeValue))）")
        flushSave()   // 预设是用户主动存的，不走 1 秒防抖
    }

    /// 套用：水印参数照旧；预设带了导出设置就连导出设置一起换（老预设没带 = 不动现在的导出设置）。
    func applyPreset(named name: String) {
        guard let preset = presets[name] else { return }
        config = preset
        if let opts = presetOptions[name] { options = opts }
        lastError = nil
        let tail = presetOptions[name].map { "（导出：\(Self.sizeLabel($0.sizeValue))）" } ?? "（这个预设没存导出设置，导出设置没动）"
        setNotice("已应用预设「\(name)」" + tail)
    }

    func deletePreset(named name: String) {
        guard presets.removeValue(forKey: name) != nil else { return }
        presetOptions.removeValue(forKey: name)
        setNotice("预设「\(name)」已删除")
        flushSave()
    }

    // MARK: - 通知

    private func setNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    private func clearNotice() {
        noticeTask?.cancel()
        notice = nil
    }

    // MARK: - 持久化

    private var statePath: URL { stateDir.appendingPathComponent("state.json") }

    private func loadState() {
        guard let data = try? Data(contentsOf: statePath) else { return }
        guard let state = try? JSONDecoder().decode(PersistState.self, from: data) else {
            // 整个文件都解不出来（不是 JSON / 被截断）：挪到一边而不是等下次保存
            // 时用默认值盖掉 —— 里面可能有几十个预设。
            let backup = stateDir.appendingPathComponent("state.json.bak")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: statePath, to: backup)
            lastError = "水印设置文件损坏，已备份为 state.json.bak，本次使用默认设置"
            return
        }
        // 文件本身能解，但 presets 是个不成形的值（手改坏了）：容错解码会给出空
        // 字典，下一次自动保存就把旧预设盖掉了 —— 先留一份备份。
        if state.presets.isEmpty,
           let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rawPresets = raw["presets"], !((rawPresets as? [String: Any])?.isEmpty ?? (rawPresets is NSNull)) {
            let backup = stateDir.appendingPathComponent("state.json.bak")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: statePath, to: backup)
            lastError = "预设数据无法读取，已备份为 state.json.bak"
        }
        config = state.config
        options = state.options
        presets = state.presets
        // 只留还在的预设的那份（手改 state.json 删了预设、没删这边的）。
        presetOptions = state.presetOptions.filter { state.presets[$0.key] != nil }
        // 现在读不到（盘没挂上）也记着路径：以前直接忘掉，下次导出悄悄没签名。
        if let path = state.signaturePath {
            signatureURL = URL(fileURLWithPath: path)
        }
        // 升级前全局记着的导出目录不直接当默认：照片进来时按它们那一场定（followShoot）。
        legacyOutputPath = state.outputPath
        legacyOutputRetired = state.outputPathRetired ?? false
        shootOutputs = state.shootOutputs ?? []
        // 上面的赋值会触发 didSet 里的 scheduleSave；刚读进来的东西没必要马上写回。
        saveTask?.cancel()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.saveState()
        }
    }

    /// 立刻落盘（预设保存、app 退出）。
    private func flushSave() {
        saveTask?.cancel()
        saveState()
    }

    private func saveState() {
        let state = PersistState(config: config, options: options,
                                 signaturePath: signatureURL?.path,
                                 outputPath: legacyOutputPath,
                                 presets: presets, presetOptions: presetOptions,
                                 shootOutputs: shootOutputs.isEmpty ? nil : shootOutputs,
                                 outputPathRetired: legacyOutputRetired ? true : nil)
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: statePath, options: .atomic)
        } catch {
            lastError = "水印设置保存失败: \(error.localizedDescription)"
        }
    }
}
