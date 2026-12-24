import Foundation

/// 31 个工具定义（v1 的 18 个 + 方案栏的 2 个 + 导出 + 设计版式的 2 个 + 导入客户选择 + 相册整本的 6 个 + 联系表）和两版 instructions
/// （DESIGN §10.1；schema 规则见 §3.0）。相册整本的 6 个（相册 A + B 第 2 波 · M）：翻页 / 改跨页、照片挪到别的跨页、换一格照片、
/// 导出前检查（只读）、印厂规格、封面；只导几个跨页、看版 PDF 并进 collage_export，换照片的候选、整本的跨页摘要并进 collage_get_state。
/// - 全部写在下面一个原始 JSON 字符串里，启动时解析一次：大字典字面量会让 Xcode 16 / Swift 6.1 的类型检查超时（5277c01）。
/// - 会随代码变的名单不写死：style / look / kit 的 enum、模板和分类的数目，启动时从 CollageStyles.all、CollageLook、
///   CollageKitID、CollageTemplates.builtin 算出来填进去。
/// - 占位：值是 "$XXX" 的字符串换成 `snippets` 里同名的那一段（通用参数、注解）或者上面那几张名单；
///   字符串里的 {{xxx}} 换成数字和名字。
/// - 前 3 个在 LABELGUI_MCP_LIVE=0 时用 description_disabled：那时 tools/list 里只有它们 3 个，
///   描述里不能提不在列表里的工具（CI 检查）。
enum MCPToolDefs {
    /// app 没开时也能用的 3 个（§10.1 第 1–3 个），LABELGUI_MCP_LIVE=0 时只注册它们。
    static let alwaysAvailable = ["app_status", "cull_list_sessions", "collage_list_templates"]

    static func tools(live: Bool) -> [[String: Any]] { live ? liveTools : disabledTools }
    static func instructions(live: Bool) -> String { live ? liveInstructions : disabledInstructions }

    static var styleKeys: [String] { CollageStyles.all.map(\.key) }
    static var lookKeys: [String] { CollageLook.allCases.map(\.rawValue) }
    static var kitIDs: [String] { CollageKitID.allCases.map(\.rawValue) }

    /// 内置模板的分类，按模板库里的顺序（第一次出现的位置）。
    static var templateCategories: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for t in CollageTemplates.builtin where !t.category.isEmpty && !seen.contains(t.category) {
            seen.insert(t.category)
            out.append(t.category)
        }
        return out
    }

    // MARK: - instructions（§10.1 定稿，原样）

    static let liveInstructions = """
    xuanpian 是本机「选片工具」（photo culling + collage）的接口，这一版只做实时：用户开着 app 时，读 app 当前打开的那一场（判决 pick/usable/reject、废片理由、章节、场、近似重复、人脸/闭眼/对焦/锐度/EXIF、预览图），以及改判、在 app 里定位照片、切场次、套拼图模板、一键成套、换封面、改标题/刊头/期号、换样式色调、存成方案、切方案、导出图片、撤销，都由 app 自己执行，窗口里当场看得到，用户按 ⌘Z 能撤。app 没开时只能看状态、列场次、列模板，其余工具返回 app_not_running：MCP 绝不会启动 app，请用户自己打开。先调 app_status。
    流程：app_status（live.state 是 live 才能用其余工具；live.open_session 是 app 当前打开的那一场，所有 session 参数都填它）→ cull_session_overview → cull_list_groups / cull_list_photos → cull_contact_sheet 成批看图（一页最多 30 张，几十张以上先看它）→ 拿不准的 cull_preview_photos 细看（眼睛、对焦用 crop=face）。要别的场次：cull_list_sessions 找到它，再 app_open_session（只能打开 app「最近场次」里的；会清掉 app 里这一场的撤销记录，先问用户）。改判用 cull_set_verdicts，给用户看用 cull_show_photos，客户发回来的选择用 cull_import_client_picks（先 dry_run 给用户看认出了哪些）；拼图先 collage_get_state（tray 是托盘里的照片数：模板、整本婚礼相册、封面都只用托盘里的照片；托盘空着就先用 collage_auto_layout 的 photos 填这一场的照片 id，不在托盘的会自动进托盘），再 collage_apply_template / collage_run_kit / collage_next_cover / collage_set_text / collage_set_style，结果里有 app 当前画面的预览；模板不合适就自己设计：collage_list_templates（include=["layout_grammar"]）看语法，collage_set_layout 把版式放进当前页（collage_auto_layout 让 app 的引擎先排一版，读回 layout 再改）；要给用户出几版设计挑，每排好一版就 collage_save_variant 存成方案（不会被下一版盖掉），collage_open_variant 切回某一版；相册改整本：collage_get_state 的 album.spreads 看每个跨页放了哪几张，collage_pages 翻页、加删挪锁跨页、镜像、单边换版式，collage_move_photos 把照片挪到别的跨页，collage_replace_photo 换一格照片（候选用 collage_get_state 的 candidates_for 拿），collage_cover 做封面，交印厂前 collage_preflight 导出前检查、collage_print_spec 看和套印厂规格；导出成图片用 collage_export（清晰度 1–3 倍，写到拼图页「导出 ▾」里设的目录；pages 只导几个跨页，proof 出给客户的看版 PDF）；撤销 AI 自己刚做的一步用 app_undo。
    出错时：user_busy 的 data.transient 为 true 是用户正在拖动或打字，等几秒再调；为 false 是开着对话框、连拍挑选或裁切，请用户先关掉，不要重试。app_outcome_unknown：用结果里的 op_id 原样再调同一个工具，不要换工具。session_not_open：先 app_status 看 open_session。其他错误按 hint 改。读到的是 app 内存里的状态（含还没存盘的改动）。图片是缩小预览，文字结果里有预览文件的路径；不要直接读原图（几十 MB）。session 可以填照片文件夹的绝对路径，也可以填 16 位 session key。
    """

    static let disabledInstructions = "xuanpian 是本机「选片工具」的接口。这个服务器设了 LABELGUI_MCP_LIVE=0：只能看状态（app_status）、列已分析的场次（cull_list_sessions）、列拼图模板（collage_list_templates）；不连正在运行的 app，也不会启动它。"

    // MARK: - 解析、填名单

    private static let liveTools: [[String: Any]] = build(live: true)
    private static let disabledTools: [[String: Any]] = build(live: false)

    private static func build(live: Bool) -> [[String: Any]] {
        guard let defs = (try? JSONSerialization.jsonObject(with: Data(definitionsJSON.utf8))) as? [[String: Any]],
              let snippets = (try? JSONSerialization.jsonObject(with: Data(snippetsJSON.utf8))) as? [String: Any] else {
            fatalError("MCPToolDefs：工具定义的 JSON 坏了")  // 字面量写错是代码 bug，mcp_smoke / --mcp-selftest 第一时间就会红
        }
        var lists: [String: Any] = ["$STYLES": styleKeys, "$LOOKS": lookKeys, "$KITS": kitIDs, "$REASONS": MCPArgs.reasonValues]
        lists["$DEADLINE_30"] = deadline(defaultSec: 30)
        lists["$DEADLINE_50"] = deadline(defaultSec: 50)
        for (k, v) in snippets { lists["$" + k] = v }
        let categories = templateCategories
        let kitNames = CollageKitID.allCases.map { "\($0.rawValue) \($0.name)" }.joined(separator: " / ")
        var words: [String: String] = ["kits": kitNames, "categories": categories.joined(separator: "、")]
        words["template_count"] = String(CollageTemplates.builtin.count)
        words["category_count"] = String(categories.count)

        var out: [[String: Any]] = []
        for def in defs {
            let name = def["name"] as? String ?? ""
            if !live && !alwaysAvailable.contains(name) { continue }
            var d = def
            if let alt = d.removeValue(forKey: "description_disabled"), !live { d["description"] = alt }
            guard let filled = fill(d, lists: lists, words: words) as? [String: Any] else { continue }
            out.append(filled)
        }
        return out
    }

    /// deadline_seconds：范围 5 到 LABELGUI_MCP_DEADLINE_SEC（§10.2），默认值超过上限时按上限。
    private static func deadline(defaultSec: Int) -> [String: Any] {
        let cap = MCPConfig.deadlineCap
        let def = min(defaultSec, cap)
        var d: [String: Any] = ["type": "integer", "minimum": 5, "maximum": cap, "default": def]
        d["description"] = "这次调用最多等几秒（默认 \(def)）"
        return d
    }

    private static func fill(_ value: Any, lists: [String: Any], words: [String: String]) -> Any {
        switch value {
        case let s as String:
            if s.hasPrefix("$"), let replacement = lists[s] { return replacement }
            guard s.contains("{{") else { return s }
            var t = s
            for (k, v) in words { t = t.replacingOccurrences(of: "{{\(k)}}", with: v) }
            return t
        case let d as [String: Any]:
            return d.mapValues { fill($0, lists: lists, words: words) }
        case let a as [Any]:
            return a.map { fill($0, lists: lists, words: words) }
        default:
            return value
        }
    }

    // MARK: - 通用参数和注解（§3.0、§9.3）

    private static let snippetsJSON = #"""
    {
      "SESSION": {"type":"string","minLength":1,"maxLength":1024,"description":"照片文件夹的绝对路径，或 cull_list_sessions 返回的 16 位 session key"},
      "OP_ID": {"type":"string","minLength":8,"maxLength":64,"description":"上一次返回 app_outcome_unknown 时，用结果里的 op_id 原样再调"},
      "REVEAL": {"type":"boolean","default":false,"description":"true = 把 app 切到对应的 tab 给用户看（不会把 app 拉到前台）"},
      "REVEAL_SHOW": {"type":"boolean","default":true,"description":"true = 把 app 切到批量页给用户看（不会把 app 拉到前台）"},
      "IF_DIGEST": {"type":"string","maxLength":64,"description":"collage_get_state 返回的 digest（并着当前页号、是否在编辑封面）；对不上说明用户刚改过或者翻了页，返回 stale_digest"},
      "INLINE": {"type":"boolean","default":true,"description":"false = 只返回文件路径，不内联图片"},
      "READ": {"readOnlyHint":true,"destructiveHint":false,"idempotentHint":true,"openWorldHint":false},
      "WRITE_IDEMPOTENT": {"readOnlyHint":false,"destructiveHint":false,"idempotentHint":true,"openWorldHint":false},
      "WRITE": {"readOnlyHint":false,"destructiveHint":false,"idempotentHint":false,"openWorldHint":false},
      "DESTRUCTIVE": {"readOnlyHint":false,"destructiveHint":true,"idempotentHint":true,"openWorldHint":false},
      "ALWAYS_LOAD": {"anthropic/alwaysLoad":true,"antigravity/alwaysLoad":true}
    }
    """#

    // MARK: - 31 个工具（顺序 = §10.1 表的 1–18，再接方案栏的 19、20、导出 21、设计版式的 22、23、导入客户选择 24、
    // 相册整本的 25–30：翻页 / 改跨页、挪照片、换照片、导出前检查、印厂规格、封面，联系表 31）

    private static let definitionsJSON = #"""
    [
    {"name":"app_status","title":"状态自检",
     "description":"先调这个（call first）。返回服务器版本、数据目录、已分析的场次数、app 是否开着以及能不能实时操作（live.state：live 才能用读场次、改判、拼图这些要 app 的工具；not_running 时它们都回 app_not_running，MCP 不会替你启动 app）、app 当前打开的场次（live.open_session，其他工具的 session 参数都填它）和 tab、预览输出目录、各种上限（单次超时、图片预算、文字上限）。不读照片，很快。live 时下一步用 cull_session_overview。",
     "description_disabled":"先调这个（call first）。返回服务器版本、数据目录、已分析的场次数、预览输出目录和各种上限。这个服务器设了 LABELGUI_MCP_LIVE=0：不连正在运行的 app，也不会启动它；另外只能列场次（cull_list_sessions）和拼图模板（collage_list_templates）。不读照片，很快。",
     "inputSchema":{"type":"object","properties":{},"additionalProperties":false},
     "annotations":"$READ","_meta":"$ALWAYS_LOAD"},

    {"name":"cull_list_sessions","title":"列出已分析的场次",
     "description":"列出选片工具里已经分析过的拍摄场次（shoot/session，就是 app 侧栏「最近场次」里的，最多 15 场）：session key、照片文件夹、张数、最后分析时间、文件夹现在是否在线、是否在受系统隐私保护的位置、是不是 app 当前打开的那一场（open_in_app）。要读或改某一场，它必须是 app 当前打开的那一场，不是就 app_open_session（会清掉 app 里这一场的撤销记录，先问用户）。不能分析新文件夹，请用户在 app 里分析。",
     "description_disabled":"列出选片工具里已经分析过的拍摄场次（shoot/session，就是 app 侧栏「最近场次」里的，最多 15 场）：session key、照片文件夹、张数、最后分析时间、文件夹现在是否在线、是否在受系统隐私保护的位置。这个服务器设了 LABELGUI_MCP_LIVE=0，不连 app，只能列出来看。不能分析新文件夹，请用户在 app 里分析。",
     "inputSchema":{"type":"object","properties":{
       "limit":{"type":"integer","minimum":1,"maximum":100,"default":30,"description":"最多列几场"}},
      "additionalProperties":false},
     "annotations":"$READ","_meta":"$ALWAYS_LOAD"},

    {"name":"collage_list_templates","title":"拼图模板与成套",
     "description":"列出拼图和相册能用的东西：内置模板（现在 {{template_count}} 个，{{category_count}} 个分类：{{categories}}），一行一个、按 template_columns 的顺序：名字、分类、照片格数、需要几张 [横图, 竖图, 方图]（null = 散落或印样，套用时现排）、extra（fit_aspects 套用时还会按照片比例重排，scatter 散落，contact_sheet 印样）；一键成套 kits（{{kits}}）；样式 style、色调 look、画布 canvas；要自己设计版式，include 里写 layout_grammar 拿语法（节点怎么写、字体、字重、取景、形状和例子，默认不列）。collage_apply_template 的 template、collage_run_kit 的 kit、collage_set_style 的 style/look、collage_set_layout 的 canvas 就取这里的值；列表里没有的画布请用户在 app 里换。",
     "description_disabled":"列出拼图和相册能用的东西：内置模板（现在 {{template_count}} 个，{{category_count}} 个分类：{{categories}}），一行一个、按 template_columns 的顺序：名字、分类、照片格数、需要几张 [横图, 竖图, 方图]（null = 散落或印样，套用时现排）、extra（fit_aspects 套用时还会按照片比例重排，scatter 散落，contact_sheet 印样）；一键成套 kits（{{kits}}）；样式 style、色调 look、画布 canvas；自己设计版式用的语法（include 里写 layout_grammar）。这个服务器设了 LABELGUI_MCP_LIVE=0，不连 app，只能列出来看。",
     "inputSchema":{"type":"object","properties":{
       "category":{"type":"string","maxLength":40,"description":"只列这个分类（或名字里含这几个字）的模板"},
       "include":{"type":"array","items":{"type":"string","enum":["templates","kits","styles","looks","canvases","layout_grammar"]},"uniqueItems":true,"description":"只要这几部分；默认是除了 layout_grammar 以外的全部"}},
      "additionalProperties":false},
     "annotations":"$READ"},

    {"name":"cull_session_overview","title":"场次概览",
     "description":"app 当前打开的那一场的选片概览：精选/可用/废片（pick/usable/reject）各多少张、废片理由计数、当前阈值和放宽建议、章节列表和每章的计数（最多 60 章，多了标 chapters_truncated，余下用 cull_list_groups kind=chapter 翻）、场（scene，按快门间隔切开的一串连拍）和近似重复组（near_duplicate）的统计、还没处理的场、多机身和对时偏移、XMP 过期了几张（xmp.stale_count：上次写 XMP 之后判决、星级或客户选中变了的，Lightroom / C1 里还是旧的，改完判决要提醒用户在 app 里重写；xmp.written 为 false 是这一场还没写过 XMP；xmp.last_written 是上次写进 XMP 的时间，旧版本写的没记就没有这个键；上次写 XMP 的记录读不进来时 written、stale_count、shared_sidecar_count 都是 null、xmp.unknown 写原因，带 xmp_state_unknown 警告 —— 这时说不清过期了几张，不是没写过）、警告、app 是否正在分析。读的是 app 内存里的状态（含还没存盘的改动），和窗口里看到的一致。要看具体照片用 cull_list_photos。",
     "inputSchema":{"type":"object","properties":{"session":"$SESSION"},"required":["session"],"additionalProperties":false},
     "annotations":"$READ"},

    {"name":"cull_list_photos","title":"列照片",
     "description":"按条件列出 app 当前打开的那一场里的照片。rows 每张一行，是按 columns 顺序的数组：id、判决、拍摄时间（已加机身对时偏移）、章节、场和场内名次、近似重复组（没有 = null）、锐度（排序用）、对焦（focus：判虚焦用，低于 thresholds.focus 判虚焦）、曝光裁切、人脸质量、人脸数；最后的 extra 是个对象，只有该说的才有：reasons 废片理由、eyes_closed 几个人闭眼、changed_by 人工改判过（ai = AI 用 cull_set_verdicts 改的、user = 用户亲手改的；没有 = 自动判的）、client_pick 客户选中、client_note 客户备注（导入客户选择时文件名后面的话，比如「去路人」）、focus_estimated 对焦是老版本分析按锐度折算的。条件之间是 AND。分页：结果里有 next_cursor，原样传回 cursor 就是下一页（超文字上限时这页少于 limit、标 truncated）；翻页中间改了判决也不会漏看，会带 session_changed:true。要完整细节（EXIF、每张脸）用 cull_get_photos；要看图先用 cull_contact_sheet 成批看，再用 cull_preview_photos 细看。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "verdict":{"type":"array","items":{"type":"string","enum":["pick","usable","reject"]},"uniqueItems":true,"description":"只列这些判决"},
       "reason":{"type":"string","enum":"$REASONS","description":"废片理由"},
       "chapter":{"type":"integer","minimum":0,"description":"只列这一章（= cull_list_groups kind=chapter 的 key）"},
       "scene":{"type":"integer","minimum":0,"description":"只列这一个场（一串连拍，不是场次；= kind=scene 的 key）"},
       "near_duplicate":{"type":"integer","minimum":0,"description":"只列这一个近似重复组（kind=near_duplicate 的 key）"},
       "body":{"type":"string","maxLength":120,"description":"只列这台机身（型号或序列号）"},
       "manual_only":{"type":"boolean","default":false,"description":"只列人工改判过的"},
       "client_pick":{"type":"boolean","description":"true = 只列客户选中的（cull_import_client_picks 导入、或用户在 app 里导入的），false = 只列没选中的；不给 = 不筛"},
       "sort":{"type":"string","enum":["time","id","sharpness"],"default":"time"},
       "limit":{"type":"integer","minimum":1,"maximum":100,"default":50},
       "cursor":{"type":"string","maxLength":512,"description":"上一页结果里的 next_cursor，原样传回"}},
      "required":["session"],"additionalProperties":false},
     "annotations":"$READ"},

    {"name":"cull_get_photos","title":"照片详情",
     "description":"app 当前打开的那一场里 1–20 张照片的完整分析：判决和理由；原图路径；相机、机身、序列号；拍摄时间（原始的和对时后的）；EXIF（快门、光圈、ISO、等效焦距、镜头）；锐度（排序用）、对焦（focus：判虚焦用，低于 thresholds.focus 判虚焦；老版本分析的按锐度折算、带 focus_estimated）、曝光裁切、人脸质量；每张脸的位置（bbox = [x0,y0,x1,y1]，0–1 归一化，左上角为原点，按 EXIF 转正后的画面，四边各外扩了 15%）、是否闭眼、眼睛开合度、面积占比；章节、场、名次、近似重复组；VLM 复审和申诉结果（有的话）；人工改判（AI 改的另有 ai_override：哪一次 op_id、哪个工具、什么时候、AI 改之前是什么）、客户选片标记 client_pick 和客户备注 client_note（客户回复里文件名后面的修图要求，比如「去路人」；有才给）。不存在的 id 列在 missing_ids；文字超上限时后面几张没给、列在 truncated_ids，再调一次拿。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "ids":{"type":"array","items":{"type":"string","minLength":1,"maxLength":128},"minItems":1,"maxItems":20,"uniqueItems":true,"description":"照片 id（文件名去掉扩展名，比如 DSCF7208）"}},
      "required":["session","ids"],"additionalProperties":false},
     "annotations":"$READ"},

    {"name":"cull_list_groups","title":"分组",
     "description":"列出 app 当前打开的那一场里的分组和成员。chapter：章节，按时间断档分出来的大段落。scene：场，相邻间隔不超过 scene_gap 秒的一串连拍，也就是 app 里的「场」；组内有名次，#1 是推荐保留的那张。near_duplicate：近似重复，画面几乎一样的照片（phash）。每组给出成员 id、判决、名次、推荐的那张，以及这一场是否还没处理（pending；pending_only=true 只列这些场）。审连拍时先用它找组，再用 cull_contact_sheet 看一整组、cull_preview_photos 细看拿不准的（一次最多 4 张）。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "kind":{"type":"string","enum":["chapter","scene","near_duplicate"]},
       "min_size":{"type":"integer","minimum":1,"maximum":100,"default":2,"description":"只列至少这么多张的组"},
       "pending_only":{"type":"boolean","default":false,"description":"只对 kind=scene：true = 只列还要人取舍的场（pending:true）"},
       "limit":{"type":"integer","minimum":1,"maximum":100,"default":30},
       "cursor":{"type":"string","maxLength":512,"description":"上一页结果里的 next_cursor，原样传回"}},
      "required":["session","kind"],"additionalProperties":false},
     "annotations":"$READ"},

    {"name":"cull_preview_photos","title":"看照片",
     "description":"看 app 当前打开的那一场里 1–4 张照片的缩小预览（内联图片），用来判断表情、闭眼、对焦、构图。图由 app 出：crop=full 是整张；crop=face 是从原图按主脸裁一块放大，和 app 连拍挑选里的放大是同一个算法，看眼睛和对焦用它（照片在受系统隐私保护的位置时只在 1024 预览上裁，细节有限）。一张时长边默认 1024，多张时每张 768，max_edge 可以在 256–1568 之间调。文字结果里有每张预览文件（存在预览输出目录里）和原图的绝对路径；inline:false 只给路径、不内联图片；几张大图超过内联预算时后面的标 truncated、不给图，改用 inline:false 能拿到全部文件。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "ids":{"type":"array","items":{"type":"string","minLength":1,"maxLength":128},"minItems":1,"maxItems":4,"uniqueItems":true,"description":"照片 id（文件名去掉扩展名，比如 DSCF7208）"},
       "crop":{"type":"string","enum":["full","face"],"default":"full"},
       "max_edge":{"type":"integer","minimum":256,"maximum":1568,"description":"长边像素；默认一张 1024、多张每张 768"},
       "inline":"$INLINE",
       "deadline_seconds":"$DEADLINE_30"},
      "required":["session","ids"],"additionalProperties":false},
     "annotations":"$READ"},

    {"name":"collage_get_state","title":"看 app 里的拼图",
     "description":"看 app 里当前拼图工程的状态（读的是 app 内存，含还没存盘的改动）：模式、页码和页数、画布尺寸 canvas、模板、样式、单独调过的样式项 style_fields、色调、标题/副标题/刊头/期号、托盘张数 tray、没上版的张数 tray_unused、每张照片的 id 和像素尺寸 tray_photos（客户选中的带 client_pick:true；一次最多 200 张，没列全时 warnings 的 tray_truncated 写明 tray_offset 从哪翻）、相册设了目标跨页数时的 album_target（spreads、min_per_spread、max_per_spread）、每个格子（path、照片 id、文字块数、在画布上的位置 rect）、这一页版式的语法 layout（可以改了发给 collage_set_layout）、选中的格子、撤销深度（最上面那一步是不是 AI 做的）、存过的方案（variants：id、名字、current = 就是现在这一版）、导出设置 export（输出目录、格式、倍数、印刷 PDF、裁切线、水印）、是否还在算、digest（拼图写工具的 if_digest 就填它；存方案不改它），后面跟一张 app 当前画面的预览图。相册另有 album：spreads（每个跨页的号 page、照片 id、锁没锁、哪种页）、印厂规格的页数合不合规（print）、封面（cover）。editing_cover 为 true 是用户（或 AI）正在编辑封面：这时 page_kind 是 cover，cells、layout 是封面那一块（page 还是回去的那个跨页）。candidates_for 填一张照片的 id，结果里多一份 candidates：能换它的照片（同连拍 / 同场 / 画面相似，带分数、用在第几个跨页、是不是废片、客户选中）和它自己所在的 page、path，照填给 collage_replace_photo。include 只要点名的几块（默认全给，托盘大时省字）。session 不填就是 app 当前打开的那一场；填了别的场次回 session_not_open。和用户切到拼图页一样，会先把这一场的拼图工程接上（托盘里照片的判决等信息按批量页刷新），所以可能顺带存一次 collage.json。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "include_preview":{"type":"boolean","default":true,"description":"要不要带 app 当前画面的预览图"},
       "max_edge":{"type":"integer","minimum":256,"maximum":1024,"default":768,"description":"预览图长边像素"},
       "candidates_for":{"type":"string","minLength":1,"maxLength":256,"description":"要换掉的那张照片的 id（托盘里的）：结果里带换它的候选"},
       "candidates_limit":{"type":"integer","minimum":1,"maximum":30,"default":12,"description":"候选最多几张（和 candidates_for 一起给）"},
       "include":{"type":"array","items":{"type":"string","enum":["tray_photos","cells","layout","album","variants"]},"uniqueItems":true,"description":"只要这几块（标量总给）"},
       "tray_offset":{"type":"integer","minimum":0,"description":"tray_photos 从第几张起（从 0 起）"},
       "inline":"$INLINE"},
      "additionalProperties":false},
     "annotations":"$READ"},

    {"name":"app_open_session","title":"在 app 里打开场次",
     "description":"让 app 打开另一场（= 侧栏「最近场次」里点它），之后其他工具就读写这一场。只能打开 cull_list_sessions 列出来的场次；照片在桌面、文稿、下载、外置盘等受系统隐私保护位置的场次回 protected_location，请用户自己在 app 里点开。切场次会清掉 app 里这一场的判决和拼图撤销记录：撤销栈不空时先回 confirm_required（data 里有会清掉几步），问过用户再带 confirm:true 调。app 正在分析时回 analysis_running。不会把 app 拉到前台。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "confirm":{"type":"boolean","default":false,"description":"用户已经同意清掉 app 里这一场的撤销记录"},
       "reveal":"$REVEAL",
       "op_id":"$OP_ID"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$DESTRUCTIVE"},

    {"name":"cull_set_verdicts","title":"改判",
     "description":"在 app 里改判（= 网格里按 1/2/3/0）：pick 精选、usable 可用、reject 废片、auto 恢复自动判决。两种写法二选一：ids + verdict 把这些照片改成同一个判决；changes 给每张各自的判决（定一场连拍：一张 pick、其余 reject，一次调用写完）。用户在窗口里当场看到；不管改几张、几种判决，一次调用都是一步撤销，用户按 ⌘Z 能撤，也可以 app_undo target=verdicts。已经是这个判决的照片不动（列在 unchanged）。AI 改的判决和用户亲手改的一样钉住、算人工改判（manual:true），另外记下出处（cull_list_photos 的 changed_by 是 ai，重开 app 也在），阈值建议不拿它们当样本；用户之后亲手再改就算用户的。连拍挑选开着时回 user_busy，app 正在分析时回 analysis_running。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "ids":{"type":"array","items":{"type":"string","minLength":1,"maxLength":128},"minItems":1,"maxItems":500,"uniqueItems":true,"description":"照片 id（文件名去掉扩展名，比如 DSCF7208），都改成 verdict；和 changes 只能用一种"},
       "verdict":{"type":"string","enum":["pick","usable","reject","auto"],"description":"ids 里的照片都改成这个"},
       "changes":{"type":"array","items":{"type":"object","properties":{
           "id":{"type":"string","minLength":1,"maxLength":128,"description":"照片 id"},
           "verdict":{"type":"string","enum":["pick","usable","reject","auto"]}},
          "required":["id","verdict"],"additionalProperties":false},
        "minItems":1,"maxItems":500,"description":"每张各自的判决，比如 [{\"id\":\"DSCF7221\",\"verdict\":\"pick\"},{\"id\":\"DSCF7222\",\"verdict\":\"reject\"}]；和 ids + verdict 只能用一种"},
       "reveal":"$REVEAL",
       "op_id":"$OP_ID"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$WRITE_IDEMPOTENT"},

    {"name":"cull_show_photos","title":"在 app 里定位照片",
     "description":"在 app 里把这些照片指给用户看（= 点选、⌘ 点选）：mode=select 选中它们、焦点落到第一张，mode=focus 只把焦点移到第一张；网格滚到那里。只改视图：不改判决、不进撤销，也不改用户的筛选（被筛选藏起来的列在 hidden_by_filter）。reveal 默认 true，切到批量页给用户看（不会把 app 拉到前台）。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "ids":{"type":"array","items":{"type":"string","minLength":1,"maxLength":128},"minItems":1,"maxItems":200,"uniqueItems":true,"description":"照片 id（文件名去掉扩展名，比如 DSCF7208）"},
       "mode":{"type":"string","enum":["select","focus"],"default":"select"},
       "reveal":"$REVEAL_SHOW"},
      "required":["session","ids"],"additionalProperties":false},
     "annotations":"$WRITE_IDEMPOTENT"},

    {"name":"collage_apply_template","title":"套模板",
     "description":"给 app 里当前的拼图套一个模板（= 拼图页左栏「模板」里点模板），画布当场换版式。template 可以写模板全名、分类名（套这个分类的第一个）或名字里的几个字，取值见 collage_list_templates。照片从托盘里挑：托盘的照片比模板的照片格少（托盘空着就一张都没有）时照样套上、多出来的格子空着，warnings 报 empty_slots（托盘怎么进见 hint）。一次调用是一步撤销（拼图页 ⌘Z，或 app_undo target=collage）。正在编辑相册封面时回 invalid_state（模板是给跨页的）。结果里有 app 当前画面的预览图。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "template":{"type":"string","minLength":1,"maxLength":80,"description":"模板全名、分类名或名字里的几个字"},
       "if_digest":"$IF_DIGEST",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session","template"],"additionalProperties":false},
     "annotations":"$WRITE_IDEMPOTENT"},

    {"name":"collage_run_kit","title":"在 app 里一键成套",
     "description":"在 app 里一键成套（= 拼图页左栏「模板 › 一键成套」）：{{kits}}。替换当前拼图工程，落地时是一步撤销。weddingAlbum 在已经排好的相册上会整本重排、不先问（界面上点会先问）：只换没锁的跨页，要保留的跨页先 collage_pages action=lock 锁住（锁住的原样留着，上面的照片不再参与编排）。要等 app 算完（最长约 50 秒）；被用户的新操作作废或用户切了场次回 superseded，没有能用的照片回 nothing_to_render（整本婚礼相册只编托盘里的照片，托盘空着先用 collage_auto_layout 的 photos 带照片进托盘；出一期托盘空着时从这一场借，按卷出印样用这一场的全部帧）。结果里有页数、封面和 app 当前画面的预览图；weddingAlbum 的 album 里 spreads_replaced 是换掉的原有跨页数、spreads_kept 是原样留着的（锁住的），之前不是相册都是 0。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "kit":{"type":"string","enum":"$KITS"},
       "spreads":{"type":"integer","minimum":0,"maximum":200,"description":"只对 weddingAlbum：目标跨页数（1 个跨页 = 摊开的两页，20 个跨页 = 40P），记进工程，之后 app 里「自动编排」也按它；0 = 改回自动（照片多少编多少）。不给 = 沿用工程里的。不删片：婚礼 fine-art 每跨页最多 3 张，只把落单的单图跨页并起来往目标凑，凑不够结果里 album.over_target 报多了几个"},
       "min_per_spread":{"type":"integer","minimum":1,"maximum":12,"description":"只对 weddingAlbum，和 spreads 一起给：每跨页最少几张（扉页不算），默认 1"},
       "max_per_spread":{"type":"integer","minimum":1,"maximum":12,"description":"只对 weddingAlbum，和 spreads 一起给：每跨页最多几张，默认 6（fine-art 自己最多 3 张）"},
       "if_digest":"$IF_DIGEST",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "deadline_seconds":"$DEADLINE_50",
       "inline":"$INLINE"},
      "required":["session","kit"],"additionalProperties":false},
     "annotations":"$WRITE"},

    {"name":"collage_next_cover","title":"换封面",
     "description":"「出一期」换下一张封面（= 拼图页「换封面」），steps 是往后换几张。当前拼图不是 collage_run_kit kit=fashionIssue 出来的回 invalid_state。落地时是一步撤销；被用户的新操作作废回 superseded。结果里有 app 当前画面的预览图。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "steps":{"type":"integer","minimum":1,"maximum":20,"default":1,"description":"往后换几张"},
       "if_digest":"$IF_DIGEST",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "deadline_seconds":"$DEADLINE_50",
       "inline":"$INLINE"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$WRITE"},

    {"name":"collage_set_text","title":"改标题/刊头/期号/文字",
     "description":"改 app 里当前拼图的文字（= 检视器「文档 › 标题和刊头」，cell_text = 选中文字以后的「格式」）：title 标题、subtitle 副标题、masthead 刊头、issue 期号；cell_text 改某个格子里第 index 个字块的第一行，必须同时带 if_digest（用户改过版式以后格子下标会指错地方；正在编辑相册封面时 cell_text 回 invalid_state，标题这些照常）。至少给一个字段，文字里可以有逗号；不管改几个字段都是一步撤销。用户正在输入框里打字时回 user_busy。结果里有 app 当前画面的预览图。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "title":{"type":"string","maxLength":60},
       "subtitle":{"type":"string","maxLength":120},
       "masthead":{"type":"string","maxLength":40},
       "issue":{"type":"string","maxLength":20},
       "cell_text":{"type":"object","properties":{
         "path":{"type":"string","maxLength":8,"pattern":"^[0-9]{0,8}$","description":"格子路径，collage_get_state 的 cells[].path"},
         "index":{"type":"integer","minimum":0,"description":"这个格子里第几个字块（从 0 开始）"},
         "text":{"type":"string","maxLength":120,"description":"新的第一行"}},
        "required":["path","index","text"],"additionalProperties":false},
       "if_digest":"$IF_DIGEST",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$WRITE_IDEMPOTENT"},

    {"name":"collage_set_style","title":"换样式/色调",
     "description":"换 app 里当前拼图的样式和色调（= 检视器「样式」）：style 是整套「纸、缝、边、框」的预设，look 是整组照片统一的色调，look_strength 是色调强度 0–1；film_grain、film_halation 是光谱胶片色调（filmSoftSkin…cineTungsten，片名见 collage_list_templates 的 looks[].reference）的颗粒、晕光 0–1（别的色调上不起作用；从别的色调换进光谱胶片、两项都是 0 又没给时，会带上这一款的起始值）；margin 外边距（四边一样，会盖掉四边不一样的边距）、gutter 缝宽、corner 圆角、background 底色（设了就是纯色底）、shape 默认的格子形状单独调（给了 style 就在预设上面改）。至少给一个；一次调用是一步撤销。和界面一样，换样式也会改「下次新建拼图沿用的默认样式」。取值见 collage_list_templates。结果里有 app 当前画面的预览图。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "style":{"type":"string","enum":"$STYLES"},
       "look":{"type":"string","enum":"$LOOKS"},
       "look_strength":{"type":"number","minimum":0,"maximum":1},
       "film_grain":{"type":"number","minimum":0,"maximum":1,"description":"光谱胶片的颗粒：0.5 ≈ 这款胶片在 35mm 底片上的真实颗粒，1 = 两倍；导出、放大才看得清"},
       "film_exposure":{"type":"number","minimum":-1,"maximum":2,"description":"冲印区的胶片曝光（档）：负片、电影负片才有，冲扫店补回一半——+1 档更亮更通透、+2 档高光被肩部压软（过曝的空气感），−1 档暗、沉；反转片上不起作用。0 = 不动"},
       "film_warmth":{"type":"number","minimum":-1,"maximum":1,"description":"冲印区的冷暖：放大机的黄、品滤色（+ = 暖、往橙走，− = 冷），在统一色温之前；反转片上相当于扫描时的色偏校正。0 = 不动"},
       "film_format":{"type":"string","enum":["135","645","66","67"],"description":"画幅：颗粒、晕光按整张照片 = 这么大的一格底片算，画幅越大颗粒越细（645 = 6×4.5、66 = 6×6、67 = 6×7）"},
       "film_halation":{"type":"number","minimum":0,"maximum":1,"description":"光谱胶片的晕光：高光边上泛红的光晕，平方刻度：0.2 ≈ 有防光晕层的真片，0.5 ≈ 防光晕层弱的片子，1 = 底片没有防光晕层"},
       "margin":{"type":"number","minimum":0,"maximum":0.25,"description":"外边距，相对画布短边；0 = 铺满"},
       "gutter":{"type":"number","minimum":0,"maximum":0.1,"description":"格子之间的缝宽，相对画布短边；0 = 没有缝"},
       "corner":{"type":"number","minimum":0,"maximum":0.25,"description":"圆角半径（格子形状是 rounded 时），相对画布短边"},
       "background":{"type":"string","maxLength":32,"description":"底色：#RRGGBB 或色名（layout_grammar.named_colors）"},
       "shape":{"type":"string","enum":["arch","circle","rect","rounded"],"description":"格子的默认形状；版式里单格写了 shape 的以单格为准"},
       "if_digest":"$IF_DIGEST",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$WRITE_IDEMPOTENT"},

    {"name":"app_undo","title":"撤销 AI 刚做的一步",
     "description":"在 app 里撤销 AI 自己刚做的那一步（用户自己的改动不会被撤）。target 必填，因为撤销按页分开：verdicts 撤判决，collage 撤拼图。只在那一步还在撤销栈顶时撤：用户之后又改过回 undo_not_ours（请用户自己在 app 里 ⌘Z），已经撤过或切过场次回 nothing_to_undo。",
     "inputSchema":{"type":"object","properties":{
       "target":{"type":"string","enum":["verdicts","collage"]},
       "session":"$SESSION",
       "op_id":"$OP_ID"},
      "required":["target"],"additionalProperties":false},
     "annotations":"$WRITE"},

    {"name":"collage_save_variant","title":"存成方案",
     "description":"把 app 里当前的拼图（画布、样式、文字、所有页、水印）存成一个方案，放进拼图页底下的「方案」栏：用户点缩略图就能切回这一版，几版并排比着挑。要给用户出几版不同的设计时，每排好一版（套模板、改字、换样式之后）调一次，name 写这一版的特点（「报纸风」「九宫格 · 春日」）；接着排下一版不会盖掉存好的。和已有的某个方案一模一样时不再存，返回那一个（changed=false）。一场最多 30 个，满了、或者 app 还在排版时回 invalid_state。不进撤销（方案栏不跟着 ⌘Z 走，app_undo 也撤不掉），存错了请用户在方案栏里右键删掉。存好的方案列在 collage_get_state 的 variants 里，切过去用 collage_open_variant；删除、改名由用户在 app 里做。结果里有 app 当前画面的预览图。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "name":{"type":"string","maxLength":40,"description":"方案名；不填 = 方案 N"},
       "if_digest":"$IF_DIGEST",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$WRITE"},

    {"name":"collage_open_variant","title":"切到方案",
     "description":"把 app 里当前的拼图换成之前存的某个方案（= 用户在方案栏里点它）：画布、样式、文字、所有页、水印都换成它存的样子；托盘照旧，它用到而托盘里已经没有的照片补回托盘（restored_photos）。variant 填 collage_get_state 或 collage_save_variant 返回的方案 id。一次调用是一步撤销（拼图页 ⌘Z，或 app_undo target=collage，回到切之前那一版）；已经是这一版时什么都不做（changed=false）。结果里有 app 当前画面的预览图。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "variant":{"type":"string","minLength":1,"maxLength":16,"description":"方案 id（collage_get_state 的 variants[].id）"},
       "if_digest":"$IF_DIGEST",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session","variant"],"additionalProperties":false},
     "annotations":"$WRITE_IDEMPOTENT"},

    {"name":"collage_export","title":"导出拼图",
     "description":"让 app 把拼图导出成图片（= 拼图页的「导出」按钮）：写进「导出 ▾」里设的输出目录，没设过就是照片文件夹里的「拼图导出」，同名的自动加 -2，不覆盖。单张模式每页一个文件（九宫格、轮播另外切好），相册每个跨页一个文件、「导出 ▾」里开着印刷 PDF 的话另出一份（有跨页没写出来就不出 PDF，缺页的不能拿去印：warnings 的 export_partial 写明缺第几个跨页；有照片的原图读不了——用了 1024 预览图、或者格子空着——同样不出 PDF，跨页图照写，export_partial 写明几张、export_degraded 列出是哪几张：请用户接上原图所在的盘再导）。有空照片格（照片格里没放照片；留白格不算）照样导出成一块底色，warnings 里报 empty_slots（带页号）。导出前另跑一遍导出前检查（同 collage_preflight；给了 pages 只算那几个跨页上的，整本的页数、封面不算），结果在 preflight（拦几条、提醒几条，各列前几条），除空照片格以外还有「拦」时多一条 preflight_blocks 警告——照样导出了，要改先看那几条（原图读不了、胶装照片跨中缝、书脊宽按别的页数填的这几样印出来要重印，先告诉用户）。pages 只导这几个跨页（「1-3, 7」，跨页号从 1 起；文件名里的序号还是原来的跨页号；部分导出不出印刷 PDF、不出封面）。proof=true 改出给客户看的看版 PDF（每个跨页一页低清，页脚印「跨页 7 / 20 · 标题」和这一页的照片文件名，有封面放第一页，「名_看版.pdf」；只对相册，不和 pages、scale、format 一起用）。有封面的相册导整本时另出「名_封面」图（勾了印刷 PDF 再加一份封面 PDF）。scale 是清晰度：1 = 画布的平台尺寸，2、3 = 版式不变、像素按倍数放大（九宫格、轮播最多 2 倍，A4、相册这些印刷画布永远 1 倍）。scale、format 不填就按「导出 ▾」里的设置，name 不填是导出那一刻的时间；variant 填方案 id 就导那个存着的方案，不用先切过去。这些参数只管这一次，不改「导出 ▾」里的设置。不改拼图、不进撤销、不弹访达窗口；要等 app 写完（大相册可能几十秒；超时的话 app 会接着导完，用同一个 op_id 再调拿结果，换新的 op_id 会再导一份）。用户正在导出时回 user_busy；app 还在排版、或者输出目录在拍摄文件夹里面（下次分析会把成品当成新照片；请用户在「导出 ▾」里点「用默认」或选拍摄文件夹外面的目录）时回 invalid_state。结果里有目录、实际用的倍数和每个文件的路径、像素尺寸、大小。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "scale":{"type":"integer","minimum":1,"maximum":3,"description":"清晰度倍数；不填 = 「导出 ▾」里选的"},
       "format":{"type":"string","enum":["jpeg","png","tiff"],"description":"不填 = 「导出 ▾」里选的"},
       "name":{"type":"string","maxLength":100,"description":"文件名（不带扩展名）；不填 = 导出那一刻的时间"},
       "variant":{"type":"string","minLength":1,"maxLength":16,"description":"方案 id（collage_get_state 的 variants[].id）；不填 = 现在这一版"},
       "pages":{"type":"string","minLength":1,"maxLength":200,"description":"只导这几个跨页，跨页号从 1 起：「3」「1-3, 7」；不填 = 全部"},
       "proof":{"type":"boolean","default":false,"description":"true = 出看版 PDF（给客户看的低清合订本），不导跨页图"},
       "if_digest":"$IF_DIGEST",
       "deadline_seconds":"$DEADLINE_50",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$WRITE"},

    {"name":"collage_set_layout","title":"设计版式",
     "description":"把你自己设计的版式放进 app 当前这一页（不用模板）：怎么切分、哪张照片放哪一格、取景、形状、完整显示、压字、文字格、留白都由 layout 定，语法和例子见 collage_list_templates（include 里写 layout_grammar）。设计之前先 collage_get_state 看 canvas（画布尺寸）、tray_photos（照片 id 和像素尺寸）和 layout（现在的版式）。照片要是托盘里或这一场的：不在托盘的会自动进托盘，要等 app 算完人脸信息。fit=true 让 app 按照片比例重算各块比例（结构不变）；默认按你写的 sizes。canvas 换画布（取值见 collage_list_templates 的 canvases），只有一页的拼图才能换。写错了回 invalid_argument 并指出错在哪（如 layout.items[1].photo），什么都不改。把读到的 layout 原样发回来不会改任何东西（changed:false），可以放心在它上面改几处再发：没改的格子里语法写不出来的设置（花字、细线、人物挡字）留着。只换当前页，等的时候用户翻了页回 superseded；页上的贴纸、手写字留着；散落版、印样页会变成普通版式；正在编辑相册封面时回 invalid_state（先 collage_pages action=go 翻到要排的跨页）。一次调用是一步撤销（含进托盘的照片）。结果里有 layout、cells（每格的位置）和 app 当前画面的预览图，看预览再调。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "layout":{"type":"string","minLength":2,"maxLength":200000,"description":"版式树的 JSON 文本，语法见 collage_list_templates（include 里写 layout_grammar）；collage_get_state 读到的 layout 写成文本就能发回来"},
       "canvas":{"type":"string","enum":["3:4","1:1","grid9","4:5","9:16","16:9","carousel3","a4","album30","album25","album20","album3020"],"description":"顺便换画布；不填 = 不换"},
       "fit":{"type":"boolean","default":false,"description":"true = 按照片比例重算各块比例（没看过照片比例时用）"},
       "if_digest":"$IF_DIGEST",
       "deadline_seconds":"$DEADLINE_50",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session","layout"],"additionalProperties":false},
     "annotations":"$WRITE_IDEMPOTENT"},

    {"name":"collage_auto_layout","title":"引擎排一版",
     "description":"让 app 的排版引擎给当前这一页排一版（和拼图页「换一批」同一个引擎，每调一次换一种）：引擎按照片比例切格子、按人脸裁切。photos 指定用哪几张（托盘里或这一场的，不在托盘的自动进托盘）；count 让 app 从托盘挑几张；都不给就用这一页现在的照片（有锁定的格子就只重排没锁的；页上没照片就从托盘挑，最多 12 张）。文字格、压字尽量留着。结果里的 layout 就是这一版的语法：想改就在它上面改几处，再 collage_set_layout 发回来。这一页是散落版的话会换成普通版式。婚礼 fine-art 相册的跨页、不给照片的印样页、正在编辑相册封面时回 invalid_state（只换左页或右页的切法用 collage_pages action=side_layout）。排的时候用户动了拼图、翻了页回 superseded，什么都不改。一次调用是一步撤销。结果里有 app 当前画面的预览图。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "photos":{"type":"array","items":{"type":"string","minLength":1,"maxLength":256},"minItems":1,"maxItems":36,"uniqueItems":true,"description":"用这几张；和 count 只能给一个"},
       "count":{"type":"integer","minimum":1,"maximum":36,"description":"从托盘挑几张；和 photos 只能给一个"},
       "if_digest":"$IF_DIGEST",
       "deadline_seconds":"$DEADLINE_50",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$WRITE"},

    {"name":"cull_import_client_picks","title":"导入客户选择",
     "description":"在 app 里导入客户的选择（= 批量页「客户 › 导入客户选择…」）：客户发回来的文字原样放进 text（微信里回的文件名、文件号 7221、确认表上的编号 12、35、78 或 12-15、确认表「复制我的选择」那一段、Pixieset 导出的 CSV），app 按和导入框同一套规则认成照片；你自己已经认出是哪几张时改用 ids（都要是这一场的，有一张不在就什么都不标）。认出的标成「客户选中」（紫心、XMP 紫色标），不改判决；一行开头是照片、后面跟着的修图要求（「DSCF7207 去路人」「7207：瘦脸」「DSCF7207 备注：黑白」）认成客户备注（notes：照片 id → 原话；new_notes 是和现在存着的不一样、这次会写进去的），和客户选中一起存，复制原片时写成「精修要求.csv」。dry_run 默认 true：只回认出了哪些（ids）、没认出的原文（unknown）、编号按哪张确认表对的（sheet）、备注和导入框里那几行预览（summary），什么都不改；照着 summary 告诉用户、用户确认了再带 dry_run:false 标上。标是加到原来的客户选中上，不清掉原来的；同一张原来有备注的换成这次的；一次调用是一步撤销（批量页 ⌘Z，或 app_undo target=verdicts，客户选中和备注一起回去），都已经是客户选中、备注也没变时什么都不做（changed=false）。导入框开着或者连拍挑选开着时回 user_busy，app 正在分析时回 analysis_running。op_id 只用来原样重发同一次调用（同一个 op_id 的 dry_run 和正式标会拿到同一份结果）。客户回复的原文会随对话发给 AI 服务商。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "text":{"type":"string","minLength":1,"maxLength":50000,"description":"客户回复的原文，原样放进来；和 ids 只能给一个"},
       "ids":{"type":"array","items":{"type":"string","minLength":1,"maxLength":128},"minItems":1,"maxItems":500,"uniqueItems":true,"description":"你已经认出的照片 id；和 text 只能给一个"},
       "dry_run":{"type":"boolean","default":true,"description":"true = 只看认出了哪些，不标；false = 标成客户选中"},
       "reveal":"$REVEAL",
       "op_id":"$OP_ID"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$WRITE_IDEMPOTENT"},

    {"name":"collage_pages","title":"翻页 / 改跨页",
     "description":"相册的跨页（单张拼图有好几页时同样，叫「页」）：action=go 翻到第 page 个（= 跨页条上点它）；add 在第 page 个（不给 = 当前这个）后面加一个空跨页并翻过去；delete 删掉 pages 里的（必须给 pages，不能全删）；move 把 pages 里的几个一起挪到第 to 个的位置（挪完它们从第 to 个开始、保持原来的先后）；lock / unlock 锁住 / 解锁（锁住的跨页「自动编排」和整本婚礼相册原样留着、上面的照片不参与编排；删、挪照样可以）；mirror 左右镜像（只翻版式，照片本身不翻、取景不变，再镜像一次翻回来）；side_layout 只给第 page 个（不给 = 当前）跨页的左页或右页换一种切法（side=left / right，step=1 往后轮、-1 往前轮；照片不变、不跨中缝；这一边只有一张、有锁住的格子回 invalid_state）。跨页号从 1 起，看 collage_get_state 的 page、pages 和 album.spreads；pages 和「导出 ▾」的范围一样写：「3」「1-3, 7」，不给 = 当前跨页（delete 例外：必须写明删哪几个）。lock、unlock、mirror、side_layout 只对相册。每个 action 都先退出封面编辑。go 只换画面、不进撤销；别的一次调用一步撤销（拼图页 ⌘Z，或 app_undo target=collage）。side_layout 第一次要在后台算几种切法（几秒），等的时候用户动了拼图、翻了页回 superseded，截止时间内没算完回 deadline_exceeded（这一次撤回了，过后也不会落），都什么都没改；用户自己点的排版（换一批、自动编排）还在算时先等它落下来，等不到回 invalid_state。结果里有现在是第几个跨页、album.spreads 和 app 当前画面的预览图。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "action":{"type":"string","enum":["go","add","delete","move","lock","unlock","mirror","side_layout"]},
       "page":{"type":"integer","minimum":1,"maximum":999,"description":"go 翻到哪个跨页；add 加在哪个后面；side_layout 换哪个跨页（不给 = 当前）"},
       "pages":{"type":"string","minLength":1,"maxLength":200,"description":"delete / move / lock / unlock / mirror 对哪几个跨页：「3」「1-3, 7」；不给 = 当前跨页（delete 必须给）"},
       "to":{"type":"integer","minimum":1,"maximum":999,"description":"move：挪完以后从第几个跨页开始"},
       "side":{"type":"string","enum":["left","right"],"description":"side_layout：换左页还是右页"},
       "step":{"type":"integer","minimum":-20,"maximum":20,"default":1,"description":"side_layout：往后轮几种（负数往前）；不能是 0"},
       "if_digest":"$IF_DIGEST",
       "deadline_seconds":"$DEADLINE_50",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session","action"],"additionalProperties":false},
     "annotations":"$WRITE"},

    {"name":"collage_move_photos","title":"照片挪到别的跨页",
     "description":"照片挪到相册的另一个跨页（= 右键那一格「移到第…个跨页」，或把托盘里的照片拖到跨页卡片上）：photos 里的照片放进第 to 个跨页，那一页按「加进现在的版式（重排）」重新排（锁住的格子不动；散落版放一张相纸）。photos 要么都在同一个跨页上（挪过去：app 先翻到那个跨页，那一页拿掉它们以后也重排；挪过去的裁切、锁定清掉，压在上面的字跟着走），要么都是托盘里还没上版的（放进去）；混着的、分在几个跨页上的分几次调。已经在第 to 个跨页上的跳过（列在 already_there）。同一张照片不会出现在两个跨页上。照片当场挪过去（一步撤销），app 再在后台把这两页精排一遍（不另压撤销；精排落下之前用户动过的页留用户的）：等精排落下来再回，截止前没落下照样成功、多一条 refining 警告（collage_get_state 的 busy.refining）。用户自己点的排版（换一批、自动编排）还在算时先等它落下来，等不到回 invalid_state，什么都没改。目标是印样页、照片不在托盘里回 invalid_state / invalid_argument。先退出封面编辑。一次调用一步撤销（拼图页 ⌘Z，或 app_undo target=collage）。结果里有 album.spreads（照片现在在哪个跨页）和 app 当前画面的预览图。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "photos":{"type":"array","items":{"type":"string","minLength":1,"maxLength":256},"minItems":1,"maxItems":36,"uniqueItems":true,"description":"要挪的照片 id"},
       "to":{"type":"integer","minimum":1,"maximum":999,"description":"挪到第几个跨页（从 1 起）"},
       "if_digest":"$IF_DIGEST",
       "deadline_seconds":"$DEADLINE_50",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session","photos","to"],"additionalProperties":false},
     "annotations":"$WRITE_IDEMPOTENT"},

    {"name":"collage_replace_photo","title":"换一格照片",
     "description":"把某一页某一格的照片换成另一张（= 选中照片格时「格式 › 换一张」点一个候选）：path 是格子（collage_get_state 的 cells[].path），with 是换上来的照片 id（托盘里的）。page 是第几个跨页（从 1 起）：给了就先翻到那个跨页（正在编辑封面的话先退出）、换它的格子；不给 = app 画布上现在这一页 —— 用户可能在你读完状态以后翻了页，相册里最好写明 page，或者带上 if_digest（digest 里并着当前页号，翻了页就回 stale_digest）。换上来的取景回到自动（按人脸），格子里的字、色调留着。候选先用 collage_get_state 的 candidates_for 拿（同连拍 / 同场 / 画面相似，带分数、在不在别的跨页上）。with 已经在这一页别的格子里 = 两格对调；在相册别的跨页的格子里 = 两格对调（结果的 swapped 写明是第几个跨页的哪一格）；只在别的跨页的散落相纸、印样里回 invalid_state。正在编辑封面时、又没给 page，换的是封面那块的格子（封面可以用跨页上已有的照片）。那一页是散落版、印样回 invalid_state。一次调用一步撤销（拼图页 ⌘Z，或 app_undo target=collage）。结果里有 app 当前画面的预览图。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "path":{"type":"string","maxLength":8,"pattern":"^[0-9]{0,8}$","description":"格子路径，collage_get_state 的 cells[].path"},
       "with":{"type":"string","minLength":1,"maxLength":256,"description":"换上来的照片 id"},
       "page":{"type":"integer","minimum":1,"maximum":999,"description":"换第几个跨页的格子（从 1 起）；不给 = 当前页"},
       "if_digest":"$IF_DIGEST",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session","path","with"],"additionalProperties":false},
     "annotations":"$WRITE_IDEMPOTENT"},

    {"name":"collage_preflight","title":"导出前检查",
     "description":"导出前检查（= 拼图页「导出 ▾」里的「导出前检查」），整本过一遍，分成 blocks（拦：导出按钮会先问的——空照片格、原图读不了（kind=source：移动硬盘没接、文件挪走了，导出只能用小预览图）、放大超过 150%、套了印厂规格时页数不合规、同一张照片用了两次、胶装时脸压中缝带 / 照片横跨中缝（fold_cross）/ 字压进中缝带、封面上的空照片格 / 放大超过 150% / 原图读不了、封面书脊宽是按别的页数填的（kind=spine：填完以后加减过跨页））和 reminders（提醒：放大 120–150%、没套印厂规格时的页数（按常见的 20–60P 看）、平铺时脸压中缝、字出安全区或平铺时压进中缝带、贴边的照片没铺进出血、首尾单页那半边有东西、印刷画布上正文还是灰条、封面放大 120–150% / 书脊是估的（kind=spine，导整本时导出按钮会另问一次）/ 太窄 / 脸贴着书脊）。每条有种类 kind、第几个跨页 page（整本的事和封面、书脊是 null）、格子 path（kind=cover 时是封面那一块的格子）、照片 id 和一句话；各列前 30 条，总数在 block_count、warn_count（warnings 是这次调用本身的提示，比如 hints_pending，不是那几条提醒）。照着改：换照片 collage_replace_photo，挪照片 collage_move_photos，跨页数不合规 collage_pages 加 / 删，规格 collage_print_spec。export_would_ask 是导出按钮会先弹的确认（title、message），null = 不会问；不给 pages 按整本算，pages 写要导的跨页（「1-3, 7」）时只看那几页（同「导出 ▾」的范围）。texts=false 只查导出按钮看的那几样（不排字，快）。路人信息还没算完时取景可能还会变（hints_pending）。不改任何东西。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "texts":{"type":"boolean","default":true,"description":"false = 不查字（字出安全区、占位正文），快"},
       "pages":{"type":"string","minLength":1,"maxLength":200,"description":"要导的跨页（「1-3, 7」）：export_would_ask 只看这几页"}},
      "required":["session"],"additionalProperties":false},
     "annotations":"$READ"},

    {"name":"collage_print_spec","title":"印厂规格",
     "description":"相册的印厂规格（= 「文档 › 画布」相册那一节）。不给参数 = 只读：现在这本的规格（名字、单页尺寸 cm、dpi、出血、安全区、装订、页数规则、首尾单页、中缝带、色彩、JPEG 质量、现在几个跨页 = 几 P、合不合规）和能套的规格（specs：内置的保守默认 + 用户自己存的）。spec 填 specs 里的 key 或名字 = 套那一套（尺寸、出血、装订、页数规则一起换，排好的版式按比例缩放）；min_pages / max_pages / page_step（印厂说的 P，1 个跨页 = 2P）、single_ends（首尾单页）、color、jpeg_quality、fold_mm（中缝带每侧多宽）单独改这本的规则，尺寸、装订不动；auto 把 jpeg_quality、fold_mm 改回自动。只对相册。内置规格不是哪家印厂的数：照印厂给的改。不新建规格（「存成规格…」请用户在 app 里点）。改的话一次调用一步撤销（拼图页 ⌘Z，或 app_undo target=collage）。结果里有 app 当前画面的预览图。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "spec":{"type":"string","minLength":1,"maxLength":80,"description":"规格的 key 或名字（specs 里的）"},
       "min_pages":{"type":"integer","minimum":2,"maximum":2000,"description":"最少几 P"},
       "max_pages":{"type":"integer","minimum":2,"maximum":2000,"description":"最多几 P"},
       "page_step":{"type":"integer","minimum":1,"maximum":40,"description":"每次加几 P"},
       "single_ends":{"type":"boolean","description":"首尾是单页（第 1 个跨页的左页、最后一个的右页贴在封板上）"},
       "color":{"type":"string","enum":["srgb","adobe_rgb"],"description":"导出的色彩"},
       "jpeg_quality":{"type":"number","minimum":0.5,"maximum":1,"description":"导出 JPEG 的质量"},
       "fold_mm":{"type":"number","minimum":0,"maximum":40,"description":"中缝带每侧多宽（mm），改的是现在这种装订的"},
       "auto":{"type":"array","items":{"type":"string","enum":["jpeg_quality","fold_mm"]},"minItems":1,"maxItems":2,"uniqueItems":true,"description":"改回自动的几项"},
       "if_digest":"$IF_DIGEST",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$WRITE_IDEMPOTENT"},

    {"name":"collage_cover","title":"相册封面",
     "description":"相册的精装封面（一整张 = 封底 | 书脊 | 封面，四周包边和出血；= 「文档 › 封面」）。不给参数 = 只读封面的设置。action=make 做封面（主图用扉页那张，没有就分数最高、有人脸的；标题、日期照扉页）；remake 按现在的扉页重做封面那块（书脊这些设置留着）；remove 去掉；edit / done 进 / 出封面编辑（= 跨页条最前面那张「封面」卡）。编辑封面时：collage_get_state 读的（page_kind 是 cover）、collage_replace_photo 换的是封面那块；collage_set_layout、collage_auto_layout、collage_apply_template 和 collage_set_text 的 cell_text 回 invalid_state；collage_pages、collage_move_photos 先退出封面编辑。字段：spine_mm 书脊宽（照印厂给的数填；spine_auto=true 改回按页数估）、wrap_mm 包边、board_mm 板厚、sheet_mm 每张内页厚（这两样只用来估书脊）、spine_title / spine_date 书脊上的字（可以用 {title}、{date}，空 = 不印）、back_photo 封底照片（托盘里的 id，空 = 不放）、back_text 封底一行字。只对相册。改的一次调用一步撤销（拼图页 ⌘Z，或 app_undo target=collage；进 / 出编辑不进撤销）。整本导出时封面另出「名_封面」图和 PDF，看版 PDF 第一页是它。结果里有封面的尺寸、书脊是不是估的、提示（书脊太窄、脸贴着书脊）；填完书脊宽又加删过跨页时 spine_stale 为 true（spine_pages 是填时的页数，导出前检查会拦）：照印厂给的新数再发 spine_mm（数没变就原样再发）；有封面时预览图是整张封面。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "action":{"type":"string","enum":["make","remake","remove","edit","done"]},
       "spine_mm":{"type":"number","minimum":0,"maximum":150,"description":"书脊宽（mm），印厂给的数"},
       "spine_auto":{"type":"boolean","description":"true = 书脊宽改回按页数估"},
       "wrap_mm":{"type":"number","minimum":0,"maximum":40,"description":"包边（mm）"},
       "board_mm":{"type":"number","minimum":0,"maximum":10,"description":"封面板厚（mm），只用来估书脊"},
       "sheet_mm":{"type":"number","minimum":0.02,"maximum":3,"description":"每张内页厚（mm），只用来估书脊"},
       "spine_title":{"type":"string","maxLength":60,"description":"书脊上的标题；空 = 不印"},
       "spine_date":{"type":"string","maxLength":40,"description":"书脊上的日期；空 = 不印"},
       "back_photo":{"type":"string","maxLength":256,"description":"封底照片 id；空 = 不放"},
       "back_text":{"type":"string","maxLength":120,"description":"封底一行字；空 = 不印"},
       "if_digest":"$IF_DIGEST",
       "reveal":"$REVEAL",
       "op_id":"$OP_ID",
       "inline":"$INLINE"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$WRITE"},

    {"name":"cull_contact_sheet","title":"联系表",
     "description":"一次看一批照片：把 app 当前打开的那一场里最多 30 张拼成一张图（联系表），每张下面写着编号、id 和判决。看很多张时先用它（一页 24 张约 2,400 token，逐张看要约 16,000），挑出拿不准的再用 cull_preview_photos 放大。选照片两种办法二选一：ids 指定这几张（按给的顺序排）；或者按条件选，条件和 cull_list_photos 一样，都不给就是整场，per_page 一页几张，结果里的 next_cursor 原样传回 cursor 看下一页（看完一页改了判决再翻也不会漏）。crop=face 每格只裁人脸，成批查闭眼、表情（没有脸的给整张）；一格只有两三百像素，判对焦还是用 cull_preview_photos 的 crop=face。结果的 rows 每张一行，按 columns 的顺序：n（图上的编号）、id、判决、场、场内名次（1 = 推荐保留的那张），最后的 extra 只有该说的才有（reasons 废片理由、eyes_closed 几个人闭眼、changed_by 谁改判的、client_pick 客户选中）；另有联系表文件的路径 file。出不了图的在图上是灰块，列在 failed_ids。",
     "inputSchema":{"type":"object","properties":{
       "session":"$SESSION",
       "ids":{"type":"array","items":{"type":"string","minLength":1,"maxLength":128},"minItems":1,"maxItems":30,"uniqueItems":true,"description":"只看这几张；不能和下面的条件、per_page、cursor 一起用"},
       "verdict":{"type":"array","items":{"type":"string","enum":["pick","usable","reject"]},"uniqueItems":true,"description":"只看这些判决"},
       "reason":{"type":"string","enum":"$REASONS","description":"废片理由"},
       "chapter":{"type":"integer","minimum":0,"description":"只看这一章（= cull_list_groups kind=chapter 的 key）"},
       "scene":{"type":"integer","minimum":0,"description":"只看这一个场（一串连拍；= kind=scene 的 key）"},
       "near_duplicate":{"type":"integer","minimum":0,"description":"只看这一个近似重复组（kind=near_duplicate 的 key）"},
       "body":{"type":"string","maxLength":120,"description":"只看这台机身（型号或序列号）"},
       "manual_only":{"type":"boolean","default":false,"description":"只看人工改判过的"},
       "client_pick":{"type":"boolean","description":"true = 只看客户选中的，false = 只看没选中的；不给 = 不筛"},
       "sort":{"type":"string","enum":["time","id","sharpness"],"default":"time"},
       "per_page":{"type":"integer","minimum":4,"maximum":30,"default":24,"description":"一页几张；越少每张越大"},
       "cursor":{"type":"string","maxLength":512,"description":"上一页结果里的 next_cursor，原样传回"},
       "crop":{"type":"string","enum":["full","face"],"default":"full"},
       "inline":"$INLINE",
       "deadline_seconds":"$DEADLINE_30"},
      "required":["session"],"additionalProperties":false},
     "annotations":"$READ"}
    ]
    """#
}
