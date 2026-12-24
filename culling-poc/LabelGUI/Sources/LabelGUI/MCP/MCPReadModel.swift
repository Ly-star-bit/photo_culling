import Foundation
import CryptoKit

/// 四个读工具的结果（DESIGN §10.4 的 MCPReadModel，§3.2 的字段）：`@MainActor` 的纯读函数 `(批量页的 store, 参数) -> DTO`。
/// **绝不给 store 的任何属性赋值**：`rejectBurstDuplicates` 这类属性的 didSet 会写设置、当场重算用户眼前的判决（§3.2）。
/// 只读已经算好的东西（items、derived、overrides、阈值），所以几千张时也是 O(n)、主线程上几毫秒。
/// v1 只有 app 在桥上调它（LiveHandlers 的 cull.read）；下一版的无头 worker 原样复用，所以放在 MCP/。
/// 结果就是 MCP 工具 text 里的那个 JSON，`--mcp` 只补 warnings（§10.4）；JSON 编码在连接队列上做。
@MainActor
enum MCPReadModel {
    enum Kind: String, CaseIterable {
        case overview, photos, get, groups

        /// 对应的 MCP 工具（参数校验按工具名查 MCPArgs.specs）。
        nonisolated var tool: String {
            switch self {
            case .overview: return "cull_session_overview"
            case .photos: return "cull_list_photos"
            case .get: return "cull_get_photos"
            case .groups: return "cull_list_groups"
            }
        }
    }

    struct Failure: Error {
        let code: String
        let message: String
        let hint: String
    }

    /// cull.read 的入口：参数已经过 MCPArgs.check（LiveHandlers 和 `--mcp` 共用同一份），场次已经核对过是 app 当前那一场。
    /// `textMax`：`--mcp` 的 text 上限（LABELGUI_MCP_TEXT_MAX，经桥传过来）；列表超了在这里截，next_cursor 才接得上。
    static func read(_ kind: Kind, store s: BatchStore, session: String, args: [String: Any],
                     textMax: Int) -> Result<[String: Any], Failure> {
        switch kind {
        case .overview: return .success(overview(s, session: session, textMax: textMax))
        case .photos: return photos(s, session: session, args: args, textMax: textMax)
        case .get: return getPhotos(s, args: args, textMax: textMax)
        case .groups: return groups(s, session: session, args: args, textMax: textMax)
        }
    }

    // MARK: - 取值的写法（§3.0）

    nonisolated static func verdictName(_ v: Verdict) -> String {
        switch v {
        case .pick: return "pick"
        case .usable: return "usable"
        case .reject: return "reject"
        }
    }

    /// 拍摄时间：照片的本地时间，不带时区；和 loadResults 解析时同一套（en_US_POSIX、当前时区），夏令时那一小时才对得上。
    static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    static func time(_ date: Date?) -> Any {
        guard let date else { return NSNull() }
        return timeFormatter.string(from: date)
    }

    /// 保留 3 位小数。非有限数原样留着，编码时 MCPJSON.sanitize 换成 null（§3.0）。
    nonisolated static func r3(_ x: Double) -> Double {
        (x * 1000).rounded() / 1000
    }

    /// 章节号：和界面上的「章节 N」一样从 1 数；没有拍摄时间的那一堆是 0（时间轴上单独一段、排最后）。
    static func chapterNo(_ item: BatchItem) -> Int {
        item.captureTime == nil ? 0 : item.chapter + 1
    }

    // MARK: - 内存状态指纹（§10.4：cursor 里的 state）

    /// 当前全部照片按顺序的 (id, 判决, 是否人工改判, 场, 近似重复组, 是否客户选中) 的 SHA-1 前 12 位。每次现算，2,000 张也是
    /// 毫秒级。客户选中（优化分析 MC-02）：cull_list_photos 能按它筛了，翻页中间导入了客户选择也要带 session_changed。
    static func stateFingerprint(_ s: BatchStore) -> String {
        var text = ""
        text.reserveCapacity(s.items.count * 32)
        let picks = s.clientPicks
        for item in s.items {
            let manual = s.isManual(item.id) ? "m" : "a"
            let client = picks.contains(item.id) ? "\tc" : ""
            text += "\(item.id)\t\(verdictName(item.verdict))\t\(manual)\t\(item.take)\t\(item.burstGroup)\(client)\n"
        }
        return MCPCursor.sha1(text, length: 12)
    }

    // MARK: - cull_session_overview

    /// chapters 一章一行：最多 chapterRowLimit 行，再按文字上限截（优化分析 MC-05：以前不封顶、不受 text_max 管）。
    static let chapterRowLimit = 60

    static func overview(_ s: BatchStore, session: String, textMax: Int = MCPJSON.textMax) -> [String: Any] {
        var out: [String: Any] = ["session": session]
        out["folder"] = s.photoDir?.path ?? NSNull()
        out["name"] = s.photoDir?.lastPathComponent ?? NSNull()
        out["photo_count"] = s.items.count
        let counts = s.verdictCounts
        out["verdict_counts"] = ["pick": counts.pick, "usable": counts.usable, "reject": counts.reject]
        out["reason_counts"] = s.reasonCounts
        out["manual_override_count"] = s.manualOverrideCount
        // 其中 AI 经实时桥改的（照样算人工改判；阈值建议不拿它们当样本）
        out["ai_override_count"] = s.aiOverrideCount
        out["client_pick_count"] = s.clientPickCount
        // 「XMP 待更新」（状态栏那一句）：LR / C1 看的是 XMP，AI 改完判决它就过期了；没写过 XMP 时 stale_count 一直是 0。
        // stale_count 和状态栏的 N 一样（含同名冲突写不了的）；shared_sidecar_count 是其中同名不同格式共用一个 .xmp、
        // app 整组不写的 —— 点重写也降不下来，单独报，不让 AI 一直叫用户去点
        let xmpStale = s.xmpStaleCount
        let xmpShared = s.xmpSharedSidecarCount
        var xmp: [String: Any] = ["stale_count": xmpStale, "written": s.xmpEverWritten, "shared_sidecar_count": xmpShared]
        // 上次写进 XMP 的时间（带时区的 ISO 8601，xmp_state.json 里记的，不是文件 mtime）：旧版本写的没记这个 = 不报
        if let at = s.xmpLastWritten { xmp["last_written"] = instantFormatter.string(from: at) }
        // xmp_state.json 在、却读不进来（BatchStore.xmpStateUnknown，优化分析 NR4）：上次写进 XMP 的是什么说不清。以前照旧报
        // written false、stale_count 0，看着像这一场没写过 XMP、AI 会说「不用重写」。现在三个数都给 null（§3.0：不知道的标量
        // 是 null），unknown 写原因，另带 warning xmp_state_unknown。读进来了的、没写过的照旧，没有 unknown 这个键。
        if let unknown = s.xmpStateUnknown {
            xmp = ["stale_count": NSNull(), "written": NSNull(), "shared_sidecar_count": NSNull(), "unknown": unknown]
        }
        out["xmp"] = xmp

        // 虚焦看的是对焦（focus，和每张照片的 focus 同一把尺），不是锐度（sharpness 只管排序）
        var thresholds: [String: Any] = ["focus": r3(s.focusThreshold)]
        thresholds["clip_pct"] = r3(s.exposureThreshold * 100)
        thresholds["face_quality"] = r3(s.faceQualityThreshold)
        thresholds["preset"] = s.currentPreset?.rawValue ?? "自定义"
        thresholds["scene_gap_sec"] = r3(s.takeGapSec)
        out["thresholds"] = thresholds
        out["threshold_suggestions"] = s.thresholdSuggestions.map { sug -> [String: Any] in
            var row: [String: Any] = ["kind": sug.kind.rawValue, "released": sug.released, "rescued": sug.rescued]
            row["current"] = r3(sug.current)
            row["suggested"] = r3(sug.suggested)
            row["current_text"] = sug.currentText
            row["suggested_text"] = sug.suggestedText
            return row
        }

        let chapters = chapterRows(s)
        out["chapters"] = Array(chapters.prefix(chapterRowLimit))
        out["chapter_warnings"] = s.chapterWarnings
        let takes = s.takeStats
        out["scenes"] = ["multi_photo_scenes": takes.takes, "photos": takes.photos, "pending": s.pendingTakeCount]
        let dups = s.burstGroupStats
        out["near_duplicates"] = ["groups": dups.groups, "photos": dups.photos]
        out["bodies"] = s.bodies.map { b -> [String: Any] in
            var row: [String: Any] = ["body": b.key, "name": b.name, "count": b.count, "offset_sec": b.offset]
            let serial: String = s.items.first(where: { $0.body == b.key })?.bodySerial ?? ""
            row["serial"] = serial.isEmpty ? NSNull() : serial
            row["first"] = time(b.first)
            row["last"] = time(b.last)
            return row
        }
        var settings: [String: Any] = ["dedupe": s.rejectBurstDuplicates, "min_keepers_per_chapter": s.minKeepersPerChapter]
        // 哪个只管这一场、哪个所有场次通用（审查 S20a）：去重按场次存，每章节最少保留是全局的提醒
        settings["dedupe_scope"] = "session"
        settings["min_keepers_scope"] = "all_sessions"
        settings["sort_order"] = s.sortOrder.rawValue
        settings["source"] = "app"
        out["settings"] = settings
        var analysis: [String: Any] = ["running": s.isRunning]
        if s.isRunning { analysis["progress_text"] = s.progressText }
        out["analysis"] = analysis

        var warnings: [[String: Any]] = []
        if s.isRunning {
            warnings.append(warning("analysis_running", "app 正在分析，结果还在变。", hint: "等 app_status 的 live.analysis.running 变成 false 再读一次"))
        }
        if s.unparsedCount > 0 {
            // 和 app 状态栏「N 张没进网格」同一个说法、同一个数（EC-01）：解不开的、上次分析取消时没轮到的都算
            let why = "解不开（文件损坏、格式不支持、分析时还在拷贝），或者上次分析取消时还没轮到"
            warnings.append(warning("unparsed_photos", "有 \(s.unparsedCount) 张照片没进网格：\(why)；不在任何计数里。",
                                    hint: "请用户在 app 里点「重新分析」（没变的照片直接复用，只补这几张）"))
        }
        if let unknown = s.xmpStateUnknown {
            // 按钮名照批量页「导出」菜单上的字（写过 / 记录读不进来的场次那一项叫「全部重写 XMP」）
            warnings.append(warning("xmp_state_unknown",
                                    "这一场上次写 XMP 的记录读不进来（\(unknown)）：说不清哪些照片的 XMP 和现在的判决对不上，"
                                        + "app 也先不提醒「XMP 待更新」。",
                                    hint: "要让 Lightroom / Capture One 读到现在的判决，请用户在 app 里点「导出 › 全部重写 XMP (LR/C1 可读)」"
                                        + "（整场重写，在 LR / C1 里改过的星级会被盖回去，先问用户；MCP 不写 XMP）"))
        }
        let xmpWritable = max(0, xmpStale - xmpShared)
        if xmpWritable > 0 {
            // 按钮名照批量页状态栏上的字（BatchView.xmpStaleLabel）：同名冲突时括号里多一句，开头「XMP 待更新」不变
            warnings.append(warning("xmp_stale", "上次写 XMP 之后有 \(xmpWritable) 张的判决、星级或客户选中变了：Lightroom / Capture One 里还是旧的。",
                                    hint: "改完以后提醒用户在 app 里点批量页状态栏橙色的「XMP 待更新 \(xmpStale) 张 · 点这里重新写入」"
                                        + "（或「导出 › 只更新改了的 \(xmpStale) 张 XMP」）重写（MCP 不写 XMP）"))
        }
        if xmpShared > 0 {
            warnings.append(warning("xmp_shared_sidecar",
                                    "\(xmpShared) 张同名不同格式的照片（比如 IMG_0001.HEIC 和 IMG_0001.JPG）共用一个 .xmp，app 不写它们的 XMP。",
                                    hint: "点重写也写不进去：请用户把其中一张挪到别的文件夹再重新分析，或者在 Lightroom / Capture One 里自己标"))
        }
        out["warnings"] = warnings
        // 章节没列全（多日旅拍上百章）：标 chapters_truncated、总数，warning 指去 cull_list_groups 翻
        func markChapters(_ o: inout [String: Any], _ kept: Int) {
            var list = (o["warnings"] as? [[String: Any]] ?? []).filter { $0["code"] as? String != "chapters_truncated" }
            o["chapters_truncated"] = true
            o["chapters_total"] = chapters.count
            list.append(warning("chapters_truncated", "一共 \(chapters.count) 章，chapters 只列了前 \(kept) 章。",
                                hint: "后面的章用 cull_list_groups kind=chapter 翻页（key 是章节号），或 cull_list_photos 带 chapter"))
            o["warnings"] = list
        }
        if chapters.count > chapterRowLimit { markChapters(&out, chapterRowLimit) }
        return MCPJSON.fittingObject(out, list: "chapters", limit: textMax, mark: markChapters)
    }

    /// 每章一行（§3.2 的 chapters）。只有一章时界面上没有时间轴（chapterSegments 是空的），这里照样给一行。
    static func chapterRows(_ s: BatchStore) -> [[String: Any]] {
        var byChapter: [Int: [BatchItem]] = [:]
        for item in s.items { byChapter[chapterNo(item), default: []].append(item) }
        var takeChapter: [Int: Int] = [:]
        for item in s.items { takeChapter[item.take] = chapterNo(item) }
        var pendingByChapter: [Int: Int] = [:]
        for take in s.pendingTakes {
            if let c = takeChapter[take] { pendingByChapter[c, default: 0] += 1 }
        }
        // 有时间的按章节号（= 时间顺序），没有时间的 0 放最后
        let order = byChapter.keys.sorted { a, b in
            if (a == 0) != (b == 0) { return b == 0 }
            return a < b
        }
        return order.map { chapter -> [String: Any] in
            let members = byChapter[chapter] ?? []
            var pick = 0
            var usable = 0
            var reject = 0
            for m in members {
                switch m.verdict {
                case .pick: pick += 1
                case .usable: usable += 1
                case .reject: reject += 1
                }
            }
            let times = members.compactMap(\.captureTime)
            let keepers = pick + usable
            var row: [String: Any] = ["chapter": chapter, "count": members.count, "pick": pick, "usable": usable, "reject": reject]
            row["start"] = time(times.min())
            row["end"] = time(times.max())
            row["undated"] = chapter == 0
            row["all_rejected"] = keepers == 0
            row["under_min"] = chapter != 0 && keepers > 0 && keepers < s.minKeepersPerChapter
            row["pending_scenes"] = pendingByChapter[chapter] ?? 0
            return row
        }
    }

    nonisolated static func warning(_ code: String, _ message: String, hint: String) -> [String: Any] {
        ["code": code, "message": message, "hint": hint]
    }

    // MARK: - cull_list_photos

    /// 按条件选出来的一页（cull_list_photos、cull_contact_sheet 共用同一套条件、排序和翻页）。
    struct Selection {
        let page: [BatchItem]
        /// 符合条件的一共几张、这一页从第几张起（从 0 起）。
        let total: Int
        let start: Int
        /// 翻页中间判决、分组或客户选中变过。
        let changed: Bool
        /// 这一页只给到第 kept 张时的 next_cursor（后面没有了 = null）。
        let cursor: (Int) -> Any
    }

    /// 选照片。翻页记的是「看到哪一张」（那张在文件夹里的序号），不是「第几张」：AI 看完一页可用的、把其中几张改成废片
    /// 再翻，这几张已经不在「可用」里了，按第几张数会把后面同样多的几张跳过去，谁也不知道漏看了。
    static func select(_ s: BatchStore, kind: String, session: String, args: [String: Any],
                       limit: Int) -> Result<Selection, Failure> {
        let verdicts: Set<String> = Set((args["verdict"] as? [String]) ?? [])
        let reason = args["reason"] as? String
        let chapter = args["chapter"].flatMap(MCPArgs.integer)
        let scene = args["scene"].flatMap(MCPArgs.integer)
        let dup = args["near_duplicate"].flatMap(MCPArgs.integer)
        let body = args["body"] as? String
        let manualOnly = args["manual_only"] as? Bool ?? false
        // 客户选中（优化分析 MC-02，审查 F11-b）：true = 只列客户选中的，false = 只列没选中的，不给 = 不筛
        let clientPick = args["client_pick"] as? Bool
        let sort = args["sort"] as? String ?? "time"

        // 筛选条件的哈希：cursor 只能用在同一组条件上（limit 不算，换页大小照样接得上）
        var filter: [String: Any] = ["sort": sort, "manual_only": manualOnly]
        filter["verdict"] = verdicts.sorted()
        filter["reason"] = reason ?? NSNull()
        filter["chapter"] = chapter ?? NSNull()
        filter["scene"] = scene ?? NSNull()
        filter["near_duplicate"] = dup ?? NSNull()
        filter["body"] = body ?? NSNull()
        filter["client_pick"] = clientPick ?? NSNull()
        let filterHash = MCPCursor.sha1(MCPJSON.string(filter), length: 12)
        let state = stateFingerprint(s)
        var asked: MCPCursor.Payload?
        if let raw = args["cursor"] as? String {
            switch MCPCursor.decode(raw, kind: kind, session: session, filter: filterHash) {
            case .failure(let f): return .failure(f)
            case .success(let c): asked = c
            }
        }

        // 先把整场排好（判决变了顺序不变），再筛：看到哪一张在这个顺序里找得到
        var all: [BatchItem] = s.items
        switch sort {
        case "id":
            all.sort { $0.id < $1.id }
        case "sharpness":
            // 锐度从高到低（同分按文件夹里的顺序）
            all.sort { a, b in a.sharpness == b.sharpness ? a.order < b.order : a.sharpness > b.sharpness }
        default:
            BatchStore.sort(&all, by: .captureTime)
        }
        // 上一页最后那张后面的都没看过；那张不在了（重新分析过）就退回按第几张数
        let seenUpTo: Int? = asked?.after.flatMap { last in all.firstIndex { $0.order == last } }
        var matched: [BatchItem] = []
        var seen = 0
        for (i, item) in all.enumerated() {
            if !verdicts.isEmpty && !verdicts.contains(verdictName(item.verdict)) { continue }
            if let reason, !item.rejectReasons.contains(reason) { continue }
            if let chapter, chapterNo(item) != chapter { continue }
            if let scene, item.take != scene { continue }
            if let dup, item.burstGroup != dup { continue }
            if let body, !bodyMatches(item, body, s) { continue }
            if manualOnly && !s.isManual(item.id) { continue }
            if let clientPick, s.clientPicks.contains(item.id) != clientPick { continue }
            matched.append(item)
            if let seenUpTo, i <= seenUpTo { seen += 1 }
        }
        let total = matched.count
        let start = min(seenUpTo == nil ? (asked?.offset ?? 0) : seen, total)
        let page = Array(matched[start..<min(total, start + limit)])
        return .success(Selection(page: page, total: total, start: start, changed: asked.map { $0.state != state } ?? false) { kept in
            guard kept > 0, start + kept < total else { return NSNull() }
            return MCPCursor.encode(.init(offset: start + kept, kind: kind, session: session, filter: filterHash, state: state,
                                          after: page[kept - 1].order))
        })
    }

    static func photos(_ s: BatchStore, session: String, args: [String: Any], textMax: Int) -> Result<[String: Any], Failure> {
        let limit = args["limit"].flatMap(MCPArgs.integer) ?? 50
        let sel: Selection
        switch select(s, kind: "photos", session: session, args: args, limit: limit) {
        case .failure(let f): return .failure(f)
        case .success(let x): sel = x
        }
        let groupSizes = s.groupSizes
        let rows: [[Any]] = sel.page.map { compactRow($0, s, groupSizes: groupSizes) }
        var out: [String: Any] = ["total": sel.total, "returned": rows.count, "columns": photoColumns, "rows": rows]
        out["offset"] = sel.start
        out["next_cursor"] = sel.cursor(rows.count)
        if sel.changed { out["session_changed"] = true }
        let fitted = MCPJSON.fittingObject(out, list: "rows", limit: textMax) { o, kept in
            o["truncated"] = true
            o["returned"] = kept
            o["next_cursor"] = sel.cursor(kept)
        }
        return .success(fitted)
    }

    /// cull_list_photos 的表头：每行是按这个顺序的数组，字段名只写一次（21 张 5,059 字 → 不到 2,000 字；几百张的场次以前
    /// 光字段名就占一大半）。最后一列 extra 是少数照片才有的那些（photoExtra），没有就不带、这一行短一格。
    static let photoColumns = ["id", "verdict", "capture_time", "chapter", "scene", "scene_rank", "near_duplicate", "sharpness",
                               "focus", "clip_pct", "face_quality", "faces", "extra"]

    /// 列表用的一行：小数位数够看就行（锐度、对焦 1 位，其余 2 位），完整的在 cull_get_photos。
    static func compactRow(_ item: BatchItem, _ s: BatchStore, groupSizes: [Int: Int]) -> [Any] {
        let r = row(item, s, groupSizes: groupSizes)
        var out: [Any] = []
        for name in photoColumns.dropLast() {
            switch name {
            case "sharpness", "focus": out.append(rounded(r[name], 10))
            case "clip_pct", "face_quality": out.append(rounded(r[name], 100))
            default: out.append(r[name] ?? NSNull())
            }
        }
        var extra = photoExtra(item, s)
        if item.focus == nil { extra["focus_estimated"] = true }
        if let note = r["client_note"] { extra["client_note"] = note }
        if !extra.isEmpty { out.append(extra) }
        return out
    }

    private static func rounded(_ value: Any?, _ scale: Double) -> Any {
        guard let x = value as? Double else { return NSNull() }
        return (x * scale).rounded() / scale
    }

    /// 少数照片才有的（没有就不写，省字）：废片理由、几个人闭眼、谁改判的、客户选中。
    static func photoExtra(_ item: BatchItem, _ s: BatchStore) -> [String: Any] {
        var e: [String: Any] = [:]
        if !item.rejectReasons.isEmpty { e["reasons"] = item.rejectReasons }
        let closed = item.faces.filter { $0.eyeClosed == true }.count
        if closed > 0 { e["eyes_closed"] = closed }
        if let by = changedBy(item.id, s) { e["changed_by"] = by }
        if s.clientPicks.contains(item.id) { e["client_pick"] = true }
        return e
    }

    /// 机身筛选：机身 key（同型号两台时带序列号）、型号、序列号、界面上显示的名字，哪个对上都算。
    static func bodyMatches(_ item: BatchItem, _ body: String, _ s: BatchStore) -> Bool {
        if item.body == body || item.camera == body || (item.bodySerial ?? "") == body { return true }
        return s.bodies.contains { $0.key == item.body && $0.name == body }
    }

    /// 一张照片的基本数据（§3.2）：值为空的字段省略。cull_get_photos 在它上面加细节，列表压成 compactRow。clip_pct 是百分数（和 thresholds.clip_pct 同一个单位）。
    static func row(_ item: BatchItem, _ s: BatchStore, groupSizes: [Int: Int]) -> [String: Any] {
        var r: [String: Any] = ["id": item.id, "verdict": verdictName(item.verdict), "reasons": item.rejectReasons]
        if let t = item.captureTime { r["capture_time"] = timeFormatter.string(from: t) }
        r["chapter"] = chapterNo(item)
        r["scene"] = item.take
        if let rank = s.takeRank[item.id] { r["scene_rank"] = rank }
        if (groupSizes[item.burstGroup] ?? 0) > 1 { r["near_duplicate"] = item.burstGroup }
        r["sharpness"] = r3(item.sharpness)
        // 判虚焦用的对焦（和 thresholds.focus 比，低于线判虚焦）；老版本分析的按锐度折算，带 focus_estimated
        r["focus"] = r3(BatchStore.focusValue(item))
        if item.focus == nil { r["focus_estimated"] = true }
        r["clip_pct"] = r3(item.worstClipPct * 100)
        if let q = item.faceQuality { r["face_quality"] = r3(q) }
        r["faces"] = item.faceCount
        r["eyes_closed"] = item.faces.filter { $0.eyeClosed == true }.count
        r["manual"] = s.isManual(item.id)
        if let by = changedBy(item.id, s) { r["changed_by"] = by }
        if s.clientPicks.contains(item.id) { r["client_pick"] = true }
        // 客户备注（导入客户选择时文件名后面的话，client_notes.json）：以前写得进、读不回（优化分析 MC-02）。有才给
        if let note = s.clientNotes[item.id], !note.isEmpty { r["client_note"] = note }
        return r
    }

    /// 人工改判是谁改的：AI 经实时桥改的（有出处）是 "ai"，其余是 "user"；不是人工改判 = nil（不带这个字段）。
    static func changedBy(_ id: String, _ s: BatchStore) -> String? {
        guard s.isManual(id) else { return nil }
        return s.aiOverride(id) != nil ? "ai" : "user"
    }

    /// AI 改判的出处时间：带时区的 ISO 8601（这是一个时刻，不是照片的拍摄时间）。
    static let instantFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone.current
        return f
    }()

    // MARK: - cull_get_photos

    static func getPhotos(_ s: BatchStore, args: [String: Any], textMax: Int) -> Result<[String: Any], Failure> {
        let ids = MCPArgs.uniqueStrings(args["ids"])
        var photos: [[String: Any]] = []
        var missing: [String] = []
        let groupSizes = s.groupSizes
        for id in ids {
            guard let item = s.item(withID: id) else {
                missing.append(id)
                continue
            }
            photos.append(detail(item, s, groupSizes: groupSizes))
        }
        if photos.isEmpty {
            return .failure(Failure(code: "photo_not_found", message: "这些 id 在 app 当前这一场里都没有：\(missing.joined(separator: ", "))。",
                                    hint: "id 是文件名去掉扩展名（比如 DSCF7208）；先 cull_list_photos 看有哪些"))
        }
        let out: [String: Any] = ["photos": photos, "missing_ids": missing]
        let fitted = MCPJSON.fittingObject(out, list: "photos", limit: textMax) { o, kept in
            o["truncated"] = true
            o["truncated_ids"] = photos.dropFirst(kept).compactMap { $0["id"] as? String }
        }
        return .success(fitted)
    }

    /// 一张照片的全部分析（§3.2 cull_get_photos）。路径只给原图（§3.0：结果里的路径只指向输出目录或原图）。
    static func detail(_ item: BatchItem, _ s: BatchStore, groupSizes: [Int: Int]) -> [String: Any] {
        var d = row(item, s, groupSizes: groupSizes)
        d["original_path"] = item.rawPath
        if item.decodePath != item.rawPath { d["decode_path"] = item.decodePath }
        d["camera"] = item.camera ?? NSNull()
        d["body"] = item.body.isEmpty ? NSNull() : item.body
        let serial: String = item.bodySerial ?? ""
        d["serial"] = serial.isEmpty ? NSNull() : serial
        d["clock_offset_sec"] = item.clockOffset
        let original: Date? = item.captureTime?.addingTimeInterval(Double(-item.clockOffset))
        d["capture_time_original"] = time(original)
        if let sub = item.captureSubsec { d["capture_subsec"] = r3(sub) }
        if let e = item.exif {
            var exif: [String: Any] = [:]
            // 老 manifest 里存过的 0（EXIF 写 0/1、转接手动镜头）= 不知道，和 summary 一样不报（不让 AI 读成「快门 0 秒」「f/0」）
            if let v = ImageLoader.positiveFinite(e.shutterSec) { exif["shutter_sec"] = v }
            if let v = ImageLoader.positiveFinite(e.aperture) { exif["aperture"] = r3(v) }
            if let v = e.iso { exif["iso"] = v }
            if let v = ImageLoader.positiveInt(e.focal35) { exif["focal_35"] = v }
            if let v = e.lens { exif["lens"] = v }
            if !e.summary.isEmpty { exif["summary"] = e.summary }
            d["exif"] = exif
        }
        d["slow_shutter"] = item.slowShutter
        if let h = item.horizonDeg { d["horizon_deg"] = r3(h) }
        d["tilted"] = item.tilted
        if let a = item.faceAreaPct { d["face_area_pct"] = r3(a) }
        d["faces_detail"] = item.faces.map { f -> [String: Any] in
            var face: [String: Any] = ["bbox": f.bbox.map { r3($0) }]
            face["eye_closed"] = f.eyeClosed ?? NSNull()
            face["ear"] = f.ear.map { r3($0) } ?? NSNull()
            face["area_pct"] = f.areaPct.map { r3($0) } ?? NSNull()
            return face
        }
        if let v = item.faceLuma { d["face_luma"] = r3(v) }
        if let v = item.frameLuma { d["frame_luma"] = r3(v) }
        if let v = item.frameLumaP99 { d["frame_luma_p99"] = r3(v) }
        d["file_corrupt"] = item.fileCorrupt
        d["near_duplicate_size"] = groupSizes[item.burstGroup] ?? 1
        if let e = item.expressionScore { d["expression_score"] = e }
        if item.vlmReject || !item.vlmCompositionIssues.isEmpty || item.vlmReason != nil {
            var vlm: [String: Any] = ["reject": item.vlmReject, "composition_issues": item.vlmCompositionIssues]
            vlm["reason"] = item.vlmReason ?? NSNull()
            d["vlm"] = vlm
        }
        if item.appealClosedEyes != nil || item.appealSubjectSharp != nil || item.appealIntentionalExposure != nil {
            var appeal: [String: Any] = ["closed_eyes": item.appealClosedEyes ?? NSNull()]
            appeal["subject_sharp"] = item.appealSubjectSharp ?? NSNull()
            appeal["intentional_exposure"] = item.appealIntentionalExposure ?? NSNull()
            appeal["reason"] = item.appealReason ?? NSNull()
            d["appeal"] = appeal
        }
        if !item.vlmRescued.isEmpty { d["vlm_rescued"] = item.vlmRescued }
        d["override"] = s.overrides[item.id].map { verdictName($0) } ?? NSNull()
        d["accepted_recommendation"] = s.overrides[item.id] != nil && !s.isManual(item.id)
        if let mark = s.aiOverride(item.id) {
            var ai: [String: Any] = ["op_id": mark.opID, "tool": mark.tool, "at": instantFormatter.string(from: mark.at)]
            ai["previous"] = mark.previous.flatMap(Verdict.init(rawValue:)).map(verdictName) ?? "auto"
            d["ai_override"] = ai
        }
        d["client_pick"] = s.clientPicks.contains(item.id)
        return d
    }

    // MARK: - cull_list_groups

    static func groups(_ s: BatchStore, session: String, args: [String: Any], textMax: Int) -> Result<[String: Any], Failure> {
        let kind = args["kind"] as? String ?? "scene"
        let minSize = args["min_size"].flatMap(MCPArgs.integer) ?? 2
        let limit = args["limit"].flatMap(MCPArgs.integer) ?? 30
        // 只列还要人取舍的场（优化分析 MC-02，审查 F11-b）：只对 kind=scene（MCPArgs.rules 挡别的）
        let pendingOnly = args["pending_only"] as? Bool ?? false
        let filter: [String: Any] = ["kind": kind, "min_size": minSize, "pending_only": pendingOnly]
        let filterHash = MCPCursor.sha1(MCPJSON.string(filter), length: 12)
        let state = stateFingerprint(s)
        var offset = 0
        var changed = false
        if let raw = args["cursor"] as? String {
            switch MCPCursor.decode(raw, kind: "groups", session: session, filter: filterHash) {
            case .failure(let f): return .failure(f)
            case .success(let c):
                offset = c.offset
                changed = c.state != state
            }
        }
        let all: [[String: Any]]
        switch kind {
        case "chapter": all = chapterGroups(s, minSize: minSize)
        case "near_duplicate": all = dupGroups(s, minSize: minSize)
        default: all = sceneGroups(s, minSize: minSize, pendingOnly: pendingOnly)
        }
        let total = all.count
        let start = min(offset, total)
        let page = Array(all[start..<min(total, start + limit)])
        var out: [String: Any] = ["kind": kind, "total": total, "returned": page.count, "groups": page, "offset": start]
        func cursor(_ next: Int) -> Any {
            next < total ? MCPCursor.encode(.init(offset: next, kind: "groups", session: session, filter: filterHash, state: state)) : NSNull()
        }
        out["next_cursor"] = cursor(start + page.count)
        if changed { out["session_changed"] = true }
        let fitted = MCPJSON.fittingObject(out, list: "groups", limit: textMax) { o, kept in
            o["truncated"] = true
            o["returned"] = kept
            o["next_cursor"] = cursor(start + kept)
        }
        return .success(fitted)
    }

    /// 一组最多列这么多个成员（一章可能有上千张）；多的标 members_truncated，用 cull_list_photos 按条件翻。
    static let memberCap = 100

    /// 场（take）：和 `--verdicts` 里「场 N (k 张)」那几行是同一个东西 —— 成员按拍摄时间，名次是场内排名（#1 推荐保留），
    /// pending = 还要人取舍（isPendingTake）。
    static func sceneGroups(_ s: BatchStore, minSize: Int, pendingOnly: Bool = false) -> [[String: Any]] {
        let pending = Set(s.pendingTakes)
        var takes: [Int] = []
        var seen = Set<Int>()
        for row in s.takeRows where !seen.contains(row.take) {
            seen.insert(row.take)
            takes.append(row.take)
        }
        takes.sort()
        var out: [[String: Any]] = []
        for take in takes {
            let members = s.members(ofTake: take)
            guard members.count >= minSize, !pendingOnly || pending.contains(take) else { continue }
            var g = groupRow(key: take, members, s) { s.takeRank[$0.id] }
            g["pending"] = pending.contains(take)
            out.append(g)
        }
        return out
    }

    /// 近似重复（burstGroup）：名次和场内名次同一把尺子（BatchStore.scoreOrder：表情 > 组里糊一截的靠后 > 人脸质量 > 锐度，
    /// 锐度门的参照只在组里没淘汰的里找），只排没被淘汰的 —— 没有人工改判时，组里拿精选的那张就是 #1。
    static func dupGroups(_ s: BatchStore, minSize: Int) -> [[String: Any]] {
        var byGroup: [Int: [BatchItem]] = [:]
        for item in s.items { byGroup[item.burstGroup, default: []].append(item) }
        var out: [[String: Any]] = []
        for key in byGroup.keys.sorted() {
            var members = byGroup[key] ?? []
            guard members.count >= minSize else { continue }
            BatchStore.sort(&members, by: .captureTime)
            let ranked = BatchStore.scoreOrder(members).filter { $0.verdict != .reject }
            var rank: [String: Int] = [:]
            if ranked.count > 1 {
                for (i, item) in ranked.enumerated() { rank[item.id] = i + 1 }
            }
            out.append(groupRow(key: key, members, s) { rank[$0.id] })
        }
        return out
    }

    /// 章节：成员按拍摄时间。名次不排（章节里不是互相取舍的关系）。
    static func chapterGroups(_ s: BatchStore, minSize: Int) -> [[String: Any]] {
        var byChapter: [Int: [BatchItem]] = [:]
        for item in s.items { byChapter[chapterNo(item), default: []].append(item) }
        let order = byChapter.keys.sorted { a, b in
            if (a == 0) != (b == 0) { return b == 0 }
            return a < b
        }
        var out: [[String: Any]] = []
        for key in order {
            var members = byChapter[key] ?? []
            guard members.count >= minSize else { continue }
            BatchStore.sort(&members, by: .captureTime)
            var g = groupRow(key: key, members, s) { _ in nil }
            g["undated"] = key == 0
            out.append(g)
        }
        return out
    }

    static func groupRow(key: Int, _ members: [BatchItem], _ s: BatchStore, rank: (BatchItem) -> Int?) -> [String: Any] {
        let times = members.compactMap(\.captureTime)
        var g: [String: Any] = ["key": key, "count": members.count]
        if let first = members.first { g["chapter"] = chapterNo(first) }
        g["start"] = time(times.min())
        g["end"] = time(times.max())
        var recommended: Any = NSNull()
        let shown = members.prefix(memberCap)
        g["members"] = shown.map { m -> [String: Any] in
            var row: [String: Any] = ["id": m.id, "verdict": verdictName(m.verdict)]
            if let by = changedBy(m.id, s) { row["changed_by"] = by }
            if let r = rank(m) {
                row["rank"] = r
                if r == 1 { recommended = m.id }
            }
            return row
        }
        // 推荐的那张可能排在截掉的后面
        if recommended is NSNull, let best = members.first(where: { rank($0) == 1 }) { recommended = best.id }
        g["recommended"] = recommended
        if members.count > memberCap { g["members_truncated"] = true }
        return g
    }
}

/// cull_list_photos / cull_contact_sheet / cull_list_groups 的 cursor（§10.4）：base64url 编码的 {offset, 筛选条件哈希, session,
/// state, 看到哪一张}。session 对不上 → invalid_argument；state（内存状态指纹）变了 → 接着给，带 session_changed:true：列照片的
/// 从看到的那一张后面接（after），分组的从同一个 offset 接。
enum MCPCursor {
    struct Payload: Equatable {
        let offset: Int
        let kind: String
        let session: String
        let filter: String
        let state: String
        /// 上一页最后那张照片在文件夹里的序号（BatchItem.order）；分组的 cursor 没有。
        var after: Int?
    }

    static func sha1(_ text: String, length: Int) -> String {
        String(sha1Data(Data(text.utf8)).prefix(length))
    }

    /// 字节的 SHA-1（40 位十六进制）：预览文件按内容起名也用它（§10.3）。
    static func sha1Data(_ data: Data) -> String {
        Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func encode(_ p: Payload) -> String {
        var obj: [String: Any] = ["o": p.offset, "k": p.kind, "s": p.session, "f": p.filter, "t": p.state]
        if let after = p.after { obj["a"] = after }
        let b64 = Data(MCPJSON.string(obj).utf8).base64EncodedString()
        return b64.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func parse(_ raw: String) -> Payload? {
        var b64 = raw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let offset = obj["o"].flatMap(MCPArgs.integer), offset >= 0,
              let kind = obj["k"] as? String, let session = obj["s"] as? String,
              let filter = obj["f"] as? String, let state = obj["t"] as? String else { return nil }
        return Payload(offset: offset, kind: kind, session: session, filter: filter, state: state,
                       after: obj["a"].flatMap(MCPArgs.integer))
    }

    static func decode(_ raw: String, kind: String, session: String, filter: String) -> Result<Payload, MCPReadModel.Failure> {
        guard let p = parse(raw), p.kind == kind else {
            return .failure(.init(code: "invalid_argument", message: "cursor 不是这个工具上一页给的。",
                                  hint: "cursor 原样传回上一页结果里的 next_cursor；从头翻就不带 cursor"))
        }
        guard p.session == session else {
            return .failure(.init(code: "invalid_argument", message: "cursor 是另一场的（app 当前打开的已经不是那一场）。",
                                  hint: "不带 cursor 从头列这一场"))
        }
        guard p.filter == filter else {
            return .failure(.init(code: "invalid_argument", message: "cursor 和这次的筛选条件对不上（换了条件就要从头翻）。",
                                  hint: "筛选条件和上一页保持一样，或者不带 cursor 从头列"))
        }
        return .success(p)
    }
}

/// 要 app 的 18 个工具的参数校验（§3.0、§10.1 的 schema）：`--mcp`（MCPLiveTools）先查一遍、早点给错，app（LiveHandlers）
/// 再按同一份查（§9.2.3：参数用和 MCP 工具同一份校验代码）。schema 里没写的属性一律不收；uniqueItems 只当提示，这里去重
/// 不报错（§3.0）。session 只看类型，和 app 当前那一场的比对在 MCPLiveTools.checkSession / app 那一侧。
/// 写工具另有几条 schema 写不出来的规矩（至少给一个字段、cell_text 要带 if_digest），见 rules。
enum MCPArgs {
    struct Problem: Error {
        let message: String
        let hint: String
    }

    enum Spec {
        case string(maxLength: Int)
        case int(ClosedRange<Int>)
        case bool
        case oneOf([String])
        case strings(count: ClosedRange<Int>, maxLength: Int, oneOf: [String]?)
        /// deadline_seconds：5 到 LABELGUI_MCP_DEADLINE_SEC（app 这一侧不查上限，`--mcp` 已经按它截过）。
        case deadline
        /// 可以是空字符串的文字（标题、刊头……：空 = 清掉 / 按标题生成）。
        case text(maxLength: Int)
        /// 数（整数也算，true / false 不算）。
        case number(ClosedRange<Double>)
        /// op_id：8–64 个字。
        case opID
        /// collage_set_text 的 cell_text：{path: 0–8 位数字, index: ≥0 的整数, text: 字符串}，别的键不收。
        case cellText
        /// collage_set_layout 的 layout（CollageLayoutSpec 的语法；照片 id 认不认得只有 app 知道）。
        case layout
        /// 颜色："#RRGGBB" 或色名（CollageLayoutSpec.namedColors）。
        case color
        /// cull_set_verdicts 的 changes：[{id, verdict}]，每张各自的判决（一次调用一步撤销）。写成对象数组而不是 {id: verdict}：
        /// 键不固定的 object 在 schema 里只能写 additionalProperties:{…}，有的客户端（Gemini / Antigravity）不认。
        case verdictChanges(count: ClosedRange<Int>)
        /// 格子路径：0–8 位数字（空 = 整页一格的根），同 cell_text 的 path。
        case cellPath
    }

    struct ToolSpec {
        let props: [String: Spec]
        let required: [String]
    }

    // 一个工具一个 let（Xcode 16 的类型检查器碰到一整个嵌套的大字面量会超时，§10.6 那条 6.1.2 门禁）
    static let session: Spec = .string(maxLength: 1024)
    static let cursor: Spec = .string(maxLength: 512)
    static let limit: Spec = .int(1...100)
    static let overviewSpec = ToolSpec(props: ["session": session], required: [])
    /// 按条件选照片的那几个参数：cull_list_photos 和 cull_contact_sheet 一样。
    static let filterProps: [String: Spec] = {
        var p: [String: Spec] = ["manual_only": .bool]
        p["verdict"] = .strings(count: 0...3, maxLength: 16, oneOf: ["pick", "usable", "reject"])
        // 取值固定（优化分析 MC-06 第 1 条）：以前写错（"blurry"）静默回 0 张，AI 会说「没有虚焦的」
        p["reason"] = .oneOf(reasonValues)
        p["chapter"] = .int(0...1_000_000)
        p["scene"] = .int(0...1_000_000_000)
        p["near_duplicate"] = .int(0...1_000_000_000)
        p["body"] = .string(maxLength: 120)
        p["sort"] = .oneOf(["time", "id", "sharpness"])
        p["client_pick"] = .bool
        return p
    }()
    static let photosSpec: ToolSpec = {
        var p = filterProps
        p["session"] = session
        p["cursor"] = cursor
        p["limit"] = limit
        return ToolSpec(props: p, required: [])
    }()
    /// 联系表一页最多几张：再多每张太小，看不出表情和构图。
    static let sheetMax = 30
    static let sheetSpec: ToolSpec = {
        var p = filterProps
        p["session"] = session
        p["cursor"] = cursor
        p["ids"] = .strings(count: 1...sheetMax, maxLength: 128, oneOf: nil)
        p["per_page"] = .int(4...sheetMax)
        p["crop"] = .oneOf(["full", "face"])
        p["inline"] = .bool
        p["deadline_seconds"] = .deadline
        return ToolSpec(props: p, required: [])
    }()
    /// 废片理由的固定取值 = BatchStore.reasonOrder（那个在 @MainActor 的 store 上，这里是 nonisolated 的校验；自检对过两份一样）。
    static let reasonValues = ["文件损坏", "连拍重复", "闭眼", "虚焦", "曝光裁切", "欠曝", "过曝", "人脸质量低", "VLM建议淘汰"]
    static let getSpec = ToolSpec(props: ["session": session, "ids": .strings(count: 1...20, maxLength: 128, oneOf: nil)],
                                  required: ["ids"])
    static let groupsSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "cursor": cursor, "limit": limit]
        p["kind"] = .oneOf(["chapter", "scene", "near_duplicate"])
        p["min_size"] = .int(1...100)
        p["pending_only"] = .bool
        return ToolSpec(props: p, required: ["kind"])
    }()
    static let previewSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "inline": .bool, "deadline_seconds": .deadline]
        p["ids"] = .strings(count: 1...4, maxLength: 128, oneOf: nil)
        p["crop"] = .oneOf(["full", "face"])
        p["max_edge"] = .int(256...1568)
        return ToolSpec(props: p, required: ["ids"])
    }()
    static let collageStateSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "include_preview": .bool, "inline": .bool]
        p["max_edge"] = .int(256...1024)
        // 换照片的候选（相册 A + B · M）：要换掉的那张、最多几张
        p["candidates_for"] = .string(maxLength: 256)
        p["candidates_limit"] = .int(1...30)
        // 只要哪几块、托盘从第几张起列（优化分析 MC-05 + 复核补 2：托盘一大每读一次 7–10 千 token，第 200 张以后读不到）
        p["include"] = .strings(count: 0...stateParts.count, maxLength: 16, oneOf: stateParts)
        p["tray_offset"] = .int(0...1_000_000)
        return ToolSpec(props: p, required: [])
    }()
    /// collage_get_state 的 include 能点名的几块（不给 include = 全给）；页码、样式、托盘张数、digest 这些标量总给。
    static let stateParts = ["tray_photos", "cells", "layout", "album", "variants"]
    /// 导出前检查（只读，相册 A + B · M）：texts = 查不查字；pages = 要导的跨页（导出按钮会不会问只看这几页）。
    static let preflightSpec: ToolSpec = {
        let p: [String: Spec] = ["session": session, "texts": .bool, "pages": .string(maxLength: 200)]
        return ToolSpec(props: p, required: [])
    }()

    // 写工具（§9.3）：reveal / op_id / if_digest / inline 是几个工具共用的
    static let digest: Spec = .text(maxLength: 64)
    static let openSpec = ToolSpec(props: ["session": session, "confirm": .bool, "reveal": .bool, "op_id": .opID], required: [])
    /// ids + verdict（这些改成同一个判决）和 changes（每张各自的）二选一：rules 查。
    static let verdictsSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "reveal": .bool, "op_id": .opID]
        p["ids"] = .strings(count: 1...500, maxLength: 128, oneOf: nil)
        p["verdict"] = .oneOf(verdictValues)
        p["changes"] = .verdictChanges(count: 1...500)
        return ToolSpec(props: p, required: [])
    }()
    static let verdictValues = ["pick", "usable", "reject", "auto"]
    static let showSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "reveal": .bool, "mode": .oneOf(["select", "focus"])]
        p["ids"] = .strings(count: 1...200, maxLength: 128, oneOf: nil)
        return ToolSpec(props: p, required: ["ids"])
    }()
    static let templateSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["template"] = .string(maxLength: 80)
        return ToolSpec(props: p, required: ["template"])
    }()
    static let kitSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["kit"] = .oneOf(MCPToolDefs.kitIDs)
        p["deadline_seconds"] = .deadline
        // 整本婚礼相册的目标跨页数（F06）：0 = 改回自动
        p["spreads"] = .int(0...200)
        p["min_per_spread"] = .int(1...12)
        p["max_per_spread"] = .int(1...12)
        return ToolSpec(props: p, required: ["kit"])
    }()
    static let coverSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["steps"] = .int(1...20)
        p["deadline_seconds"] = .deadline
        return ToolSpec(props: p, required: [])
    }()
    static let textSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["title"] = .text(maxLength: 60)
        p["subtitle"] = .text(maxLength: 120)
        p["masthead"] = .text(maxLength: 40)
        p["issue"] = .text(maxLength: 20)
        p["cell_text"] = .cellText
        return ToolSpec(props: p, required: [])
    }()
    static let styleSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["style"] = .oneOf(MCPToolDefs.styleKeys)
        p["look"] = .oneOf(MCPToolDefs.lookKeys)
        p["look_strength"] = .number(0...1)
        p["film_grain"] = .number(0...1)
        p["film_halation"] = .number(0...1)
        p["film_exposure"] = .number(-1...2)
        p["film_warmth"] = .number(-1...1)
        p["film_format"] = .oneOf(CollageFilmFormat.allCases.map(\.rawValue))
        p["margin"] = .number(0...0.25)
        p["gutter"] = .number(0...0.1)
        p["corner"] = .number(0...0.25)
        p["background"] = .color
        p["shape"] = .oneOf(CollageLayoutSpec.shapes.keys.sorted())
        return ToolSpec(props: p, required: [])
    }()
    static let setLayoutSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["layout"] = .layout
        p["canvas"] = .oneOf(MCPInProcessTools.canvasAliases)
        p["fit"] = .bool
        p["deadline_seconds"] = .deadline
        return ToolSpec(props: p, required: ["layout"])
    }()
    static let autoLayoutSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["photos"] = .strings(count: 1...CollageLayoutSpec.maxLeaves, maxLength: 256, oneOf: nil)
        p["count"] = .int(1...CollageLayoutSpec.maxLeaves)
        p["deadline_seconds"] = .deadline
        return ToolSpec(props: p, required: [])
    }()
    static let saveVariantSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["name"] = .text(maxLength: 40)
        return ToolSpec(props: p, required: [])
    }()
    static let openVariantSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["variant"] = .string(maxLength: 16)
        return ToolSpec(props: p, required: ["variant"])
    }()
    static let exportSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID]
        p["scale"] = .int(1...3)
        p["format"] = .oneOf(CollageExport.Format.allCases.map(\.rawValue))
        p["name"] = .text(maxLength: 100)
        p["variant"] = .string(maxLength: 16)
        p["deadline_seconds"] = .deadline
        // 只导几个跨页、看版 PDF（相册 A + B · M）
        p["pages"] = .string(maxLength: 200)
        p["proof"] = .bool
        return ToolSpec(props: p, required: [])
    }()
    // 相册整本的 5 个写工具（相册 A + B · M）：一个工具一个 let（6.1.2 的类型检查）
    static let pageActions = ["go", "add", "delete", "move", "lock", "unlock", "mirror", "side_layout"]
    static let pagesSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["action"] = .oneOf(pageActions)
        p["page"] = .int(1...999)
        p["pages"] = .string(maxLength: 200)
        p["to"] = .int(1...999)
        p["side"] = .oneOf(["left", "right"])
        p["step"] = .int(-20...20)
        p["deadline_seconds"] = .deadline
        return ToolSpec(props: p, required: ["action"])
    }()
    static let movePhotosSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["photos"] = .strings(count: 1...CollageLayoutSpec.maxLeaves, maxLength: 256, oneOf: nil)
        p["to"] = .int(1...999)
        p["deadline_seconds"] = .deadline
        return ToolSpec(props: p, required: ["photos", "to"])
    }()
    static let replacePhotoSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["path"] = .cellPath
        p["with"] = .string(maxLength: 256)
        // 换哪个跨页的格子（优化分析 A8）：不给 = 当前页
        p["page"] = .int(1...999)
        return ToolSpec(props: p, required: ["path", "with"])
    }()
    static let printSpecSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["spec"] = .string(maxLength: 80)
        p["min_pages"] = .int(CollagePrintRules.pageLimit)
        p["max_pages"] = .int(CollagePrintRules.pageLimit)
        p["page_step"] = .int(CollagePrintRules.stepRange)
        p["single_ends"] = .bool
        p["color"] = .oneOf(printColors)
        p["jpeg_quality"] = .number(CollagePrintRules.qualityRange)
        p["fold_mm"] = .number(CollagePrintRules.foldRangeMM)
        p["auto"] = .strings(count: 1...2, maxLength: 16, oneOf: ["jpeg_quality", "fold_mm"])
        return ToolSpec(props: p, required: [])
    }()
    static let printColors = ["srgb", "adobe_rgb"]
    static let coverActions = ["make", "remake", "remove", "edit", "done"]
    /// 封面的字段（改的；action 不算）。
    static let coverFields = ["spine_mm", "spine_auto", "wrap_mm", "board_mm", "sheet_mm", "spine_title", "spine_date",
                              "back_photo", "back_text"]
    static let bookCoverSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "if_digest": digest, "reveal": .bool, "op_id": .opID, "inline": .bool]
        p["action"] = .oneOf(coverActions)
        p["spine_mm"] = .number(CollageBookCover.spineRange)
        p["spine_auto"] = .bool
        p["wrap_mm"] = .number(CollageBookCover.wrapRange)
        p["board_mm"] = .number(CollageBookCover.boardRange)
        p["sheet_mm"] = .number(CollageBookCover.sheetRange)
        p["spine_title"] = .text(maxLength: 60)
        p["spine_date"] = .text(maxLength: 40)
        p["back_photo"] = .text(maxLength: 256)
        p["back_text"] = .text(maxLength: 120)
        return ToolSpec(props: p, required: [])
    }()
    static let undoSpec: ToolSpec = {
        let p: [String: Spec] = ["session": session, "op_id": .opID, "target": .oneOf(["verdicts", "collage"])]
        return ToolSpec(props: p, required: ["target"])
    }()
    /// 导入客户选择：text（客户回复的原文）和 ids 给一个（rules 查）。
    static let clientPicksSpec: ToolSpec = {
        var p: [String: Spec] = ["session": session, "dry_run": .bool, "reveal": .bool, "op_id": .opID]
        p["text"] = .string(maxLength: clientReplyMaxLength)
        p["ids"] = .strings(count: 1...500, maxLength: 128, oneOf: nil)
        return ToolSpec(props: p, required: [])
    }()
    /// 客户回复原文的上限（微信里回的几行、确认表「复制我的选择」、几百行的 CSV 都放得下）。
    static let clientReplyMaxLength = 50_000

    /// 每个工具认的参数和必填的（session 不在必填里：它的规矩在路由表，§10.2）。
    static let specs: [String: ToolSpec] = {
        var s: [String: ToolSpec] = [
            "cull_session_overview": overviewSpec, "cull_list_photos": photosSpec, "cull_get_photos": getSpec,
            "cull_list_groups": groupsSpec, "cull_preview_photos": previewSpec, "collage_get_state": collageStateSpec,
        ]
        s["cull_contact_sheet"] = sheetSpec
        s["app_open_session"] = openSpec
        s["cull_set_verdicts"] = verdictsSpec
        s["cull_show_photos"] = showSpec
        s["collage_apply_template"] = templateSpec
        s["collage_run_kit"] = kitSpec
        s["collage_next_cover"] = coverSpec
        s["collage_set_text"] = textSpec
        s["collage_set_style"] = styleSpec
        s["app_undo"] = undoSpec
        s["collage_save_variant"] = saveVariantSpec
        s["collage_open_variant"] = openVariantSpec
        s["collage_export"] = exportSpec
        s["collage_set_layout"] = setLayoutSpec
        s["collage_auto_layout"] = autoLayoutSpec
        s["cull_import_client_picks"] = clientPicksSpec
        s["collage_pages"] = pagesSpec
        s["collage_move_photos"] = movePhotosSpec
        s["collage_replace_photo"] = replacePhotoSpec
        s["collage_preflight"] = preflightSpec
        s["collage_print_spec"] = printSpecSpec
        s["collage_cover"] = bookCoverSpec
        return s
    }()

    /// schema 写不出来的几条（§9.3）：改字、换样式至少给一个字段；cell_text 必须同时带 if_digest（格子下标在用户改过版式
    /// 以后会指错地方）。
    static func rules(_ tool: String, _ args: [String: Any]) -> Problem? {
        func given(_ k: String) -> Bool { args[k] != nil && !(args[k] is NSNull) }
        switch tool {
        case "collage_set_text":
            guard ["title", "subtitle", "masthead", "issue", "cell_text"].contains(where: given) else {
                return Problem(message: "collage_set_text 至少要给一个字段：title、subtitle、masthead、issue、cell_text。", hint: "")
            }
            if given("cell_text") && !given("if_digest") {
                return Problem(message: "cell_text 必须同时带 if_digest。",
                               hint: "先 collage_get_state 拿 digest 和 cells[].path，再带着 if_digest 调（用户改过版式以后格子下标会指错地方）")
            }
        case "collage_set_style":
            guard ["style", "look", "look_strength", "film_grain", "film_halation", "film_exposure", "film_warmth", "film_format",
                   "margin", "gutter", "corner", "background", "shape"].contains(where: given) else {
                return Problem(message: "collage_set_style 至少要给一个字段：style、look、look_strength、film_grain、film_halation、film_exposure、film_warmth、film_format、margin、gutter、corner、background、shape。", hint: "取值见 collage_list_templates")
            }
        case "collage_auto_layout":
            if given("photos") && given("count") {
                return Problem(message: "photos 和 count 只能给一个：photos 指定用哪几张，count 让 app 从托盘挑几张。", hint: "")
            }
        case "cull_set_verdicts":
            if given("changes") {
                if given("ids") || given("verdict") {
                    return Problem(message: "ids + verdict 和 changes 只能用一种：ids + verdict 是这些照片改成同一个判决，changes 是每张各自的判决。",
                                   hint: "一场里一张 pick、其余 reject 这种，全写进 changes：[{\"id\":\"…\",\"verdict\":\"pick\"}, …]")
                }
            } else if !given("ids") || !given("verdict") {
                return Problem(message: "cull_set_verdicts 要给 ids + verdict（这些照片改成同一个判决），或者 changes（每张各自的判决）。",
                               hint: "能用的参数：changes、ids、op_id、reveal、session、verdict")
            }
        case "cull_import_client_picks":
            if given("text") == given("ids") {
                return Problem(message: "text 和 ids 要给一个、只能给一个：text 是客户回复的原文（app 来认），ids 是你已经认出的照片 id。",
                               hint: "客户在微信里回的那段话原样放进 text")
            }
        case "cull_list_groups":
            if args["pending_only"] as? Bool == true, (args["kind"] as? String ?? "scene") != "scene" {
                return Problem(message: "pending_only 只对 kind=scene（场）。",
                               hint: "章节里还有几场没处理看 cull_session_overview 的 chapters[].pending_scenes；近似重复组没有「待处理」")
            }
        case "cull_contact_sheet":
            if given("ids"), let other = (filterProps.keys.sorted() + ["cursor", "per_page"]).first(where: given) {
                return Problem(message: "ids 不和 \(other) 一起用：ids 是指定这几张，其余是按条件选、一页一页翻。",
                               hint: "只留一种；ids 一次最多 \(sheetMax) 张")
            }
        case "collage_get_state":
            if given("candidates_limit") && !given("candidates_for") {
                return Problem(message: "candidates_limit 要和 candidates_for 一起给。", hint: "candidates_for 填要换掉的那张照片的 id")
            }
        case "collage_export":
            if args["proof"] as? Bool == true, let other = ["pages", "scale", "format"].first(where: given) {
                return Problem(message: "proof（看版 PDF）是整本低清的一份，不和 \(other) 一起用。",
                               hint: "只导几个跨页用 pages（不带 proof）；看版 PDF 去掉 \(other) 再调")
            }
        case "collage_pages", "collage_print_spec", "collage_cover":
            return albumRules(tool, args)
        default:
            break
        }
        return nil
    }

    /// 相册整本那几个工具里 schema 写不出来的（相册 A + B · M）：每个 action 认哪几个参数、至少给一个字段、互相冲突的。
    static func albumRules(_ tool: String, _ args: [String: Any]) -> Problem? {
        func given(_ k: String) -> Bool { args[k] != nil && !(args[k] is NSNull) }
        switch tool {
        case "collage_pages":
            let action = args["action"] as? String ?? ""
            // 每个 action 认的参数（别的给了就是写错了：比如 go 带了 pages，多半是想 move）
            let allowed: [String: Set<String>] = [
                "go": ["page"], "add": ["page"], "delete": ["pages"], "move": ["pages", "to"], "lock": ["pages"],
                "unlock": ["pages"], "mirror": ["pages"], "side_layout": ["page", "side", "step"],
            ]
            let mine = allowed[action] ?? []
            if let extra = ["page", "pages", "to", "side", "step"].first(where: { given($0) && !mine.contains($0) }) {
                let list = mine.sorted().joined(separator: "、")
                return Problem(message: "action=\(action) 不用 \(extra)（它认的是：\(list.isEmpty ? "没有别的参数" : list)）。",
                               hint: "page 是一个跨页号（go / add / side_layout），pages 是几个跨页（delete / move / lock / unlock / mirror），to 只给 move")
            }
            if action == "go" && !given("page") {
                return Problem(message: "action=go 要给 page：翻到第几个跨页（从 1 起）。", hint: "跨页号看 collage_get_state 的 album.spreads")
            }
            // delete 必须点名删哪几个（优化分析 A8）：以前不给 = 删当前跨页，AI 读完状态以后用户翻了页，删掉的是用户刚翻到的那个
            if action == "delete" && !given("pages") {
                return Problem(message: "action=delete 要给 pages：删哪几个跨页（从 1 起）。",
                               hint: "写成「3」「1-3, 7」；跨页号看 collage_get_state 的 album.spreads")
            }
            if action == "move" && !given("to") {
                return Problem(message: "action=move 要给 to：挪完以后从第几个跨页开始。", hint: "pages 不给 = 挪当前跨页")
            }
            if action == "side_layout" && !given("side") {
                return Problem(message: "action=side_layout 要给 side：left 或 right。", hint: "")
            }
            if given("step"), args["step"].flatMap(integer) == 0 {
                return Problem(message: "step 不能是 0：1 往后轮一种，-1 往前轮一种。", hint: "")
            }
        case "collage_print_spec":
            if let both = ["jpeg_quality", "fold_mm"].first(where: { given($0) && uniqueStrings(args["auto"]).contains($0) }) {
                return Problem(message: "\(both) 又给了数、又写在 auto 里：只能选一个。", hint: "auto 是改回自动")
            }
            if let lo = args["min_pages"].flatMap(integer), let hi = args["max_pages"].flatMap(integer), lo > hi {
                return Problem(message: "min_pages（\(lo)）比 max_pages（\(hi)）大。", hint: "P 是单页，1 个跨页 = 2P")
            }
        case "collage_cover":
            let action = args["action"] as? String
            let fields = coverFields.filter(given)
            if let a = action, ["remove", "edit", "done"].contains(a), let f = fields.first {
                let why = a == "remove" ? "去掉封面" : "进 / 出封面编辑"
                return Problem(message: "action=\(a)（\(why)）不和字段一起用（给了 \(f)）。",
                               hint: "先改字段（可以带 action=make / remake），再单独调一次 action=\(a)")
            }
            if given("spine_mm") && given("spine_auto") {
                return Problem(message: "spine_mm 和 spine_auto 只能给一个：spine_mm 是印厂给的书脊宽，spine_auto 是改回按页数估。", hint: "")
            }
            if given("spine_auto") && args["spine_auto"] as? Bool != true {
                return Problem(message: "spine_auto 只认 true（改回按页数估）；要填书脊宽用 spine_mm。", hint: "")
            }
        default:
            break
        }
        return nil
    }

    /// JSON 里的整数（true / false、带小数的都不算）。
    static func integer(_ raw: Any) -> Int? {
        MCPInProcessTools.integer(raw)
    }

    /// 字符串数组去重（保持顺序）；不是数组 = 空。
    static func uniqueStrings(_ raw: Any?) -> [String] {
        var seen = Set<String>()
        return ((raw as? [Any]) ?? []).compactMap { $0 as? String }.filter { seen.insert($0).inserted }
    }

    /// nil = 没问题。`deadlineCap`：`--mcp` 的 LABELGUI_MCP_DEADLINE_SEC（app 一侧传 nil，不查上限）。
    static func check(_ tool: String, _ args: [String: Any], deadlineCap: Int? = nil) -> Problem? {
        guard let spec = specs[tool] else { return Problem(message: "没有这个工具：\(tool)", hint: "") }
        let names = spec.props.keys.sorted().joined(separator: "、")
        if let extra = args.keys.sorted().first(where: { spec.props[$0] == nil }) {
            return Problem(message: "\(tool) 不认参数 \(extra)。", hint: "能用的参数：\(names)")
        }
        for name in spec.required where args[name] == nil || args[name] is NSNull {
            return Problem(message: "\(tool) 缺必填参数 \(name)。", hint: "能用的参数：\(names)")
        }
        for name in args.keys.sorted() {
            guard let s = spec.props[name], let value = args[name], !(value is NSNull) else { continue }
            if let problem = checkValue(name, value, s, deadlineCap: deadlineCap) { return problem }
        }
        return rules(tool, args)
    }

    static func checkValue(_ name: String, _ value: Any, _ spec: Spec, deadlineCap: Int?) -> Problem? {
        switch spec {
        case .string(let maxLength):
            guard let s = value as? String, !s.isEmpty, s.count <= maxLength else {
                return Problem(message: "\(name) 要是 1–\(maxLength) 个字的字符串。", hint: "")
            }
        case .int(let range):
            guard let n = integer(value), range.contains(n) else {
                return Problem(message: "\(name) 要是 \(range.lowerBound)–\(range.upperBound) 的整数。", hint: "")
            }
        case .bool:
            guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
                return Problem(message: "\(name) 要是 true 或 false。", hint: "")
            }
        case .oneOf(let allowed):
            guard let s = value as? String, allowed.contains(s) else {
                return Problem(message: "\(name) 只能是 \(allowed.joined(separator: " / "))。", hint: "")
            }
        case .strings(let count, let maxLength, let allowed):
            guard let list = value as? [Any], list.allSatisfy({ $0 is String }) else {
                return Problem(message: "\(name) 要是字符串数组。", hint: "")
            }
            let unique = uniqueStrings(list)
            guard count.contains(unique.count) else {
                return Problem(message: "\(name) 要 \(count.lowerBound)–\(count.upperBound) 个（去重以后）。", hint: "")
            }
            for s in unique {
                guard !s.isEmpty, s.count <= maxLength else {
                    return Problem(message: "\(name) 里每一项要是 1–\(maxLength) 个字。", hint: "")
                }
                if let allowed, !allowed.contains(s) {
                    return Problem(message: "\(name) 里的值只能是 \(allowed.joined(separator: " / "))，不认 \(s)。", hint: "")
                }
            }
        case .deadline:
            let cap = deadlineCap ?? 600
            guard let n = integer(value), (5...max(5, cap)).contains(n) else {
                return Problem(message: "\(name) 要是 5–\(max(5, cap)) 的整数（秒）。", hint: "上限是 LABELGUI_MCP_DEADLINE_SEC")
            }
        case .text(let maxLength):
            guard let s = value as? String, s.count <= maxLength else {
                return Problem(message: "\(name) 要是最多 \(maxLength) 个字的字符串。", hint: "")
            }
        case .number(let range):
            guard let x = number(value), range.contains(x) else {
                return Problem(message: "\(name) 要是 \(range.lowerBound)–\(range.upperBound) 之间的数。", hint: "")
            }
        case .opID:
            guard let s = value as? String, (8...64).contains(s.count) else {
                return Problem(message: "\(name) 要是 8–64 个字的字符串。", hint: "原样传回上一次结果里的 op_id")
            }
        case .cellText:
            return checkCellText(name, value)
        case .layout:
            if case .failure(let p) = CollageLayoutSpec.parse(value, maxCells: CollageLayoutSpec.wireCells, isKnownPhoto: { _ in true }) {
                return Problem(message: "版式写错了：\(p.text)", hint: "语法见 collage_list_templates 的 layout_grammar")
            }
        case .color:
            do {
                _ = try CollageLayoutSpec.color(value, path: name)
            } catch {
                return Problem(message: (error as? CollageLayoutSpec.Problem)?.text ?? "\(name) 不是颜色。", hint: "")
            }
        case .verdictChanges(let count):
            if case .failure(let p) = verdictChanges(value, name: name, count: count) { return p }
        case .cellPath:
            guard let s = value as? String, s.utf8.count <= 8, s.utf8.allSatisfy({ (48...57).contains($0) }) else {
                return Problem(message: "\(name) 要是 0–8 位数字的格子路径（整页一格是空字符串）。", hint: "取 collage_get_state 的 cells[].path")
            }
        }
        return nil
    }

    /// changes 解出来：[(id, 判决名)]，按给的顺序、同一张重复给同一个判决的去重。同一张给了两个不同的判决、键不对、
    /// 判决不认、张数不在范围里都是错。LiveHandlers 执行时用同一个函数取值。
    static func verdictChanges(_ value: Any?, name: String = "changes",
                               count: ClosedRange<Int> = 1...500) -> Result<[(id: String, verdict: String)], Problem> {
        let shape = Problem(message: "\(name) 要写成 [{\"id\":\"DSCF7208\",\"verdict\":\"pick\"}, …]：id 是 1–128 个字的照片 id，"
                            + "verdict 只能是 " + verdictValues.joined(separator: " / ") + "。", hint: "")
        guard let list = value as? [Any] else { return .failure(shape) }
        var out: [(id: String, verdict: String)] = []
        var seen: [String: String] = [:]
        for raw in list {
            guard let obj = raw as? [String: Any], Set(obj.keys) == ["id", "verdict"],
                  let id = obj["id"] as? String, !id.isEmpty, id.count <= 128,
                  let verdict = obj["verdict"] as? String, verdictValues.contains(verdict) else { return .failure(shape) }
            if let before = seen[id] {
                guard before == verdict else {
                    return .failure(Problem(message: "\(name) 里 \(id) 给了两个不同的判决（\(before)、\(verdict)）。", hint: "一张照片只写一次"))
                }
                continue
            }
            seen[id] = verdict
            out.append((id: id, verdict: verdict))
        }
        guard count.contains(out.count) else {
            return .failure(Problem(message: "\(name) 要 \(count.lowerBound)–\(count.upperBound) 张（去重以后）。", hint: ""))
        }
        return .success(out)
    }

    /// JSON 里的数（整数、小数都算；true / false、非有限数不算）。
    static func number(_ raw: Any) -> Double? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let x = n.doubleValue
        return x.isFinite ? x : nil
    }

    static func checkCellText(_ name: String, _ value: Any) -> Problem? {
        let shape = Problem(message: "\(name) 要写成 {\"path\":\"00\",\"index\":0,\"text\":\"…\"}：path 是 0–8 位数字的格子路径，"
                            + "index 是这一格里第几个字块（从 0 开始），text 是新的第一行（最多 120 个字）。",
                            hint: "path 取 collage_get_state 的 cells[].path")
        // text 和 subtitle 同一个上限：只靠 1 MiB 的请求上限的话，一行上兆的字会写进用户的工程、每次重画都排一遍
        guard let obj = value as? [String: Any], Set(obj.keys) == ["path", "index", "text"],
              let path = obj["path"] as? String, path.utf8.count <= 8, path.utf8.allSatisfy({ (48...57).contains($0) }),
              let index = obj["index"].flatMap(integer), index >= 0,
              let text = obj["text"] as? String, text.count <= 120 else { return shape }
        return nil
    }
}
