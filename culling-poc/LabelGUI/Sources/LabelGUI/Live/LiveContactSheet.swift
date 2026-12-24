import Foundation
import AppKit
import CoreText
import ImageIO

/// 联系表（cull_contact_sheet）：几十张照片拼成一张图、每张下面写编号、id 和判决，AI 看一眼就知道这一批是什么。
/// 逐张看（cull_preview_photos）一次 4 张，300 张要 75 次、约 20 万 token；联系表一页 24 张，13 次、约 3 万。
/// 和 cull.preview 同一条路：主线程上只选照片、复制 BatchItem；解码、裁脸、排版、编码在 Task.detached 里。
extension LiveHandlers {
    /// 一页默认几张：横图 5 列 5 行、竖图 8 列 3 行上下，每张还看得清表情。
    static let sheetDefault = 24

    /// params {"session","args":{ids | 筛选条件 + per_page + cursor, crop},"budget_kb"}。
    static func contactSheet(_ req: LiveServer.Request, live: LiveServer, model: AppModel) async -> LiveServer.Reply {
        let args = req.params["args"] as? [String: Any] ?? [:]
        if let p = MCPArgs.check("cull_contact_sheet", args) { return invalid(p.message, hint: p.hint) }
        let batch = model.batch
        guard let key = currentKey(batch), req.params["session"] as? String == key else { return sessionNotOpen(live, model) }
        var out: [String: Any] = [:]
        var items: [BatchItem] = []
        var missing: [String] = []
        if args["ids"] != nil, !(args["ids"] is NSNull) {
            for id in MCPArgs.uniqueStrings(args["ids"]) {
                if let item = batch.item(withID: id) { items.append(item) } else { missing.append(id) }
            }
            guard !items.isEmpty else {
                return .failure("photo_not_found", "这些 id 在 app 当前这一场里都没有：\(missing.joined(separator: ", "))",
                                ["hint": "id 是文件名去掉扩展名；先 cull_list_photos 看有哪些"])
            }
            out["total"] = items.count
            out["offset"] = 0
            out["next_cursor"] = NSNull()
        } else {
            let perPage = args["per_page"].flatMap(MCPArgs.integer) ?? sheetDefault
            switch MCPReadModel.select(batch, kind: "sheet", session: key, args: args, limit: perPage) {
            case .failure(let f):
                return .failure(f.code, f.message, ["hint": f.hint])
            case .success(let sel):
                items = sel.page
                out["total"] = sel.total
                out["offset"] = sel.start
                out["next_cursor"] = sel.cursor(items.count)
                if sel.changed { out["session_changed"] = true }
            }
        }
        let face = args["crop"] as? String == "face"
        out["crop"] = face ? "face" : "full"
        out["returned"] = items.count
        out["missing_ids"] = missing
        out["columns"] = sheetColumns
        out["rows"] = items.enumerated().map { i, item -> [Any] in sheetRow(i + 1, item, batch) }
        out["pending_writes"] = live.pendingWrites
        // 条件没选中一张（或者这一场是空的）：照实回 0 张、没有图，不算错
        guard !items.isEmpty else {
            out["warnings"] = [[String: Any]]()
            out["failed_ids"] = [String]()
            return .result(out)
        }
        let protected = previewReadsProtected(folder: batch.photoDir?.path ?? "", items: items) { isProtectedFolder($0, live: live) }
        let job = ContactSheetJob(items: items, face: face, protected: protected,
                                  budget: min(max(LiveWire.int(req.params["budget_kb"]) ?? 600, 1), 20_000) * 1024,
                                  originalSeconds: min(Double(req.deadlineMs) / 1000 * 0.4, 12),
                                  gone: req.clientGone)
        let box = LiveBox(job)
        let done = await Task.detached(priority: .userInitiated) { LiveBox(box.value.run()) }.value.value
        guard let image = done.image else {
            return .failure("preview_missing", "这几张的预览文件没有、原图也读不了",
                            ["hint": "请用户在 app 里点「重新分析」补回预览", "failed_ids": done.failed])
        }
        out["failed_ids"] = done.failed
        out["warnings"] = done.warnings
        out["width"] = image.width
        out["height"] = image.height
        out["bytes"] = image.data.count
        out["jpeg_b64"] = image.data.base64EncodedString()
        return .result(out)
    }

    /// 每张一行，n 是图上的编号。extra 和 cull_list_photos 的一样，没有就不带。
    static let sheetColumns = ["n", "id", "verdict", "scene", "scene_rank", "extra"]

    static func sheetRow(_ n: Int, _ item: BatchItem, _ s: BatchStore) -> [Any] {
        var row: [Any] = [n, item.id, MCPReadModel.verdictName(item.verdict), item.take, s.takeRank[item.id] ?? NSNull()]
        let extra = MCPReadModel.photoExtra(item, s)
        if !extra.isEmpty { row.append(extra) }
        return row
    }
}

/// 联系表的出图部分：不在主线程上，不碰 store，只拿复制出来的 BatchItem。
/// - crop=full：全用分析预览（1024），不读原图；预览没有、又不在受保护位置才从原图解。
/// - crop=face：按脸裁紧（全部主体脸 + 一圈），预览上够清楚就用预览，不够才从原图解 —— 只解到这一格要的大小，不整幅解。
///   受保护位置一次都不去打开原图（§10.3），脸小的会糊，warning 里说。没有人脸的照片给整张。
/// - 解原图一共只花 originalSeconds 秒：JPEG 一张不到 0.1 秒，RAW 可能要一秒多，三十张会超过截止时间、整张图都拿不到。
///   到点以后剩下的用预览（预览也没有的是灰块），warning 里说是哪几张。
struct ContactSheetJob: @unchecked Sendable {
    let items: [BatchItem]
    let face: Bool
    let protected: Bool
    let budget: Int
    let originalSeconds: Double
    let gone: LiveFlag

    struct Output {
        var image: LiveImages.Encoded?
        var failed: [String] = []
        var warnings: [[String: Any]] = []
    }

    /// 一格要画什么：从哪个文件、整幅多大（转正以后）、取哪一块（归一化，左上原点）。
    private struct Source {
        let width: Double
        let height: Double
        let crop: CGRect
        /// 预览文件没有，得从原图解。
        let original: Bool
        var aspect: Double { (crop.width * width) / max(1, crop.height * height) }
    }

    func run() -> Output {
        var out = Output()
        var fromOriginal: [String] = []
        var unreadable: [String] = []
        var small: [String] = []
        var late: [String] = []
        // 解原图花掉的时间（只算解原图的，预览很快）
        var spent = 0.0
        let sources: [Source?] = items.map { item in gone.isSet ? nil : source(item) }
        guard !gone.isSet, sources.contains(where: { $0 != nil }) else {
            out.failed = items.map(\.id)
            return out
        }
        let plan = Self.layout(aspects: sources.map { $0?.aspect ?? 1.5 })
        guard let ctx = Self.canvas(width: plan.width, height: plan.height) else { return out }
        for (i, item) in items.enumerated() {
            if gone.isSet { return out }
            let cell = plan.cells[i]
            var picture: CGImage?
            if let src = sources[i] {
                let started = Date()
                let got = render(item, src, cell: cell, late: spent >= originalSeconds)
                if got.original { spent += Date().timeIntervalSince(started) }
                picture = got.image
                if got.late { late.append(item.id) }
                if got.unreadable { unreadable.append(item.id) }
                if got.small { small.append(item.id) }
                if src.original && picture != nil { fromOriginal.append(item.id) }
            }
            if picture == nil { out.failed.append(item.id) }
            Self.draw(picture, number: i + 1, id: item.id, verdict: item.verdict, cell: cell, in: ctx, height: plan.height)
        }
        if !late.isEmpty {
            out.warnings.append(MCPReadModel.warning(
                "original_skipped", "从原图取画面太慢（多半是 RAW），后面 \(late.count) 张没再读原图：有预览的用预览放大，会糊，别拿它判对焦；没有预览的是灰块。这几张是 \(late.joined(separator: "、"))。",
                hint: "这几张用 ids 再调一次，或者 per_page 调小"))
        }
        if out.failed.count == items.count { return out }
        if !fromOriginal.isEmpty {
            out.warnings.append(MCPReadModel.warning("preview_file_missing", "\(fromOriginal.count) 张的分析预览不在了，是从原图现解的。",
                                                     hint: "请用户在 app 里点「重新分析」补回预览"))
        }
        if !small.isEmpty {
            out.warnings.append(MCPReadModel.warning(
                "protected_location", "照片在系统隐私保护的位置（桌面、文稿、下载、外置盘……），没有读原图：\(small.count) 张的脸在预览上太小，放大以后是糊的，别拿它判对焦。",
                hint: "要看原图细节，请用户把照片挪到别处（比如 ~/Pictures）重新分析"))
        }
        if !unreadable.isEmpty {
            out.warnings.append(MCPReadModel.warning(
                "original_unreadable", "原图读不到（\(unreadable.prefix(3).joined(separator: "、"))\(unreadable.count > 3 ? "……" : "")，共 \(unreadable.count) 张）：脸是从预览上放大的，会糊，别拿它判对焦。",
                hint: "照片文件夹可能被挪走了或者卷没挂上；请用户在 app 里看一下"))
        }
        if let sheet = ctx.makeImage() {
            out.image = LiveImages.encode(sheet, maxEdge: max(plan.width, plan.height), limit: budget)
        }
        return out
    }

    // MARK: - 每格的来源

    private func source(_ item: BatchItem) -> Source? {
        var size = Self.pixelSize(item.previewPath)
        var original = false
        if size == nil, !protected {
            LiveImages.originalOpens.record(item.decodePath)
            size = Self.pixelSize(item.decodePath)
            original = true
        }
        guard let size else { return nil }
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        let crop = face ? (Self.faceRegion(LiveImages.faceBoxes(item), aspect: size.width / size.height) ?? whole) : whole
        return Source(width: size.width, height: size.height, crop: crop, original: original)
    }

    /// 转正以后的宽高：只读文件头，不解码。
    static func pixelSize(_ path: String) -> (width: Double, height: Double)? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path, isDirectory: false) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w >= 1, h >= 1 else { return nil }
        let turned = ((props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) >= 5
        return turned ? (h, w) : (w, h)
    }

    /// 全部主体脸的外框再放宽一圈（最大那张脸的 0.45 倍），夹在画面里。没有脸 = nil。
    /// 不用 CompareZoom.region：它四周至少留 600 px，是给人拖着看的，缩进一格以后脸只剩一点点。
    static func faceRegion(_ faces: [[Double]], aspect: Double) -> CGRect? {
        let boxes: [CGRect] = faces.filter { $0.count == 4 && $0[2] > $0[0] && $0[3] > $0[1] }.map { b in
            CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1])
        }
        guard let first = boxes.first else { return nil }
        let union = boxes.dropFirst().reduce(first) { $0.union($1) }
        // 归一化的宽高单位不一样：边距按像素算（宽按 aspect、高按 1），再换回各自的单位
        let side: Double = boxes.map { max(Double($0.width) * aspect, Double($0.height)) }.max() ?? 0
        let pad: Double = side * 0.45
        let region = union.insetBy(dx: -pad / aspect, dy: -pad).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return region.width > 0 && region.height > 0 ? region : nil
    }

    private struct Rendered {
        var image: CGImage?
        /// 去解过原图（不管成没成）、原图读不到、受保护所以没读而预览又不够清楚、来不及读原图。
        var original = false
        var unreadable = false
        var small = false
        var late = false
    }

    private func render(_ item: BatchItem, _ src: Source, cell: CGRect, late: Bool) -> Rendered {
        var out = Rendered()
        // 这一格要的大小折回整幅是多大
        let fullW: Double = Double(cell.width) / Double(src.crop.width)
        let fullH: Double = Double(cell.height) / Double(src.crop.height)
        let need = Int(max(fullW, fullH).rounded(.up))
        let isCrop = src.crop.width < 1 || src.crop.height < 1
        func fromOriginal() -> CGImage? {
            out.original = true
            LiveImages.originalOpens.record(item.decodePath)
            return LiveImages.thumbnail(item.decodePath, maxEdge: min(need, 20_000)).flatMap { Self.cut($0, src.crop) }
        }
        if src.original {
            out.late = late
            if !late { out.image = fromOriginal() }
            return out
        }
        let previewEdge = Int(max(src.width, src.height))
        // 差两成以内看不出来，不值得去解原图
        let short = isCrop && Double(need) > Double(previewEdge) * 1.2
        if short {
            if protected {
                out.small = true
            } else if late {
                out.late = true
            } else if let image = fromOriginal() {
                out.image = image
                return out
            } else {
                out.unreadable = true
            }
        }
        out.image = LiveImages.thumbnail(item.previewPath, maxEdge: min(need, previewEdge)).flatMap { Self.cut($0, src.crop) }
        return out
    }

    private static func cut(_ image: CGImage, _ crop: CGRect) -> CGImage? {
        if crop.width >= 1 && crop.height >= 1 { return image }
        let w = Double(image.width)
        let h = Double(image.height)
        let rect = CGRect(x: Double(crop.minX) * w, y: Double(crop.minY) * h, width: Double(crop.width) * w, height: Double(crop.height) * h)
        return image.cropping(to: rect.integral)
    }

    // MARK: - 排版

    /// 画布上限：长边 1568 是 API 不再缩小的边界；高 1176（4:3）时一页约 2,350 token。
    static let maxWidth = 1568
    static let maxHeight = 1176
    static let gap = 8.0
    static let label = 22.0

    struct Plan {
        let width: Int
        let height: Int
        /// 每张照片的框（左上原点，整数像素），下面紧跟一条 `label` 高的字。
        let cells: [CGRect]
    }

    /// 每行一样高、从左到右、从上到下：横竖混排也不留大片空白，照片大小好比较。行高取放得下的最大值。
    static func layout(aspects raw: [Double]) -> Plan {
        // 全景、长条夹一夹：不然一张就占掉一整行
        let aspects = raw.map { $0.isFinite ? min(max($0, 0.4), 3.0) : 1.5 }
        func rows(_ h: Double) -> [[Int]] {
            var out: [[Int]] = []
            var x = 0.0
            for (i, a) in aspects.enumerated() {
                let w = (a * h).rounded(.down)
                if out.isEmpty || x + gap + w + gap > Double(maxWidth) {
                    out.append([i])
                    x = gap + w
                } else {
                    out[out.count - 1].append(i)
                    x += gap + w
                }
            }
            return out
        }
        func tall(_ h: Double) -> Double { gap + Double(rows(h).count) * (h + label + gap) }
        // 一两张时也不放得比预览还大；行高越大行数只增不减，二分得准
        var lo = 60
        var hi = 640
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if tall(Double(mid)) <= Double(maxHeight) { lo = mid } else { hi = mid - 1 }
        }
        let h = Double(lo)
        var cells: [CGRect] = []
        var y = gap
        var used = 0.0
        for row in rows(h) {
            var x = gap
            for i in row {
                let w = min((aspects[i] * h).rounded(.down), Double(maxWidth) - 2 * gap)
                cells.append(CGRect(x: x, y: y, width: w, height: h))
                x += w + gap
            }
            used = max(used, x)
            y += h + label + gap
        }
        return Plan(width: Int(used), height: Int(y), cells: cells)
    }

    // MARK: - 画

    private static func canvas(width: Int, height: Int) -> CGContext? {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(srgbRed: 0.13, green: 0.13, blue: 0.13, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high
        return ctx
    }

    /// 一格：照片（比例夹过的按原比例居中）+ 下面一条字「编号 id 判决」。没有图的画灰块、写「没有预览」，不悄悄少一张。
    private static func draw(_ image: CGImage?, number: Int, id: String, verdict: Verdict, cell: CGRect, in ctx: CGContext,
                             height: Int) {
        let total = Double(height)
        let box = CGRect(x: Double(cell.minX), y: total - Double(cell.maxY), width: Double(cell.width), height: Double(cell.height))
        if let image {
            let scale: Double = min(Double(box.width) / Double(image.width), Double(box.height) / Double(image.height))
            var w: Double = Double(image.width) * scale
            var h: Double = Double(image.height) * scale
            // 取整差一两个像素的直接铺满，免得每张边上一条线
            if Double(box.width) - w < 3 { w = Double(box.width) }
            if Double(box.height) - h < 3 { h = Double(box.height) }
            ctx.draw(image, in: CGRect(x: Double(box.midX) - w / 2, y: Double(box.midY) - h / 2, width: w, height: h))
        } else {
            ctx.setFillColor(CGColor(srgbRed: 0.3, green: 0.3, blue: 0.3, alpha: 1))
            ctx.fill(box)
            let note = line("没有预览", color: white, bold: false)
            let width = CTLineGetTypographicBounds(note, nil, nil, nil)
            ctx.textPosition = CGPoint(x: Double(box.midX) - width / 2, y: Double(box.midY) - 5)
            CTLineDraw(note, ctx)
        }
        let baseline = Double(box.minY) - label + 7
        let left = Double(cell.minX)
        let mark = line(verdict.rawValue, color: color(verdict), bold: true)
        let markWidth = CTLineGetTypographicBounds(mark, nil, nil, nil)
        let head = line("\(number)", color: CGColor(srgbRed: 1, green: 0.85, blue: 0.3, alpha: 1), bold: true)
        let headWidth = CTLineGetTypographicBounds(head, nil, nil, nil)
        ctx.textPosition = CGPoint(x: left, y: baseline)
        CTLineDraw(head, ctx)
        // id 太长从中间省略：编号还在，对得上文字结果里的那一行
        let room = Double(cell.width) - headWidth - markWidth - 14
        let name = line(id, color: white, bold: false)
        var x = left + headWidth + 6
        if room > 20, let fitted = CTLineCreateTruncatedLine(name, room, .middle, line("…", color: white, bold: false)) {
            ctx.textPosition = CGPoint(x: x, y: baseline)
            CTLineDraw(fitted, ctx)
            x += CTLineGetTypographicBounds(fitted, nil, nil, nil) + 8
        }
        ctx.textPosition = CGPoint(x: x, y: baseline)
        CTLineDraw(mark, ctx)
    }

    private static let white = CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1)

    private static func color(_ v: Verdict) -> CGColor {
        switch v {
        case .pick: return CGColor(srgbRed: 0.35, green: 0.88, blue: 0.45, alpha: 1)
        case .usable: return CGColor(srgbRed: 0.45, green: 0.72, blue: 1, alpha: 1)
        case .reject: return CGColor(srgbRed: 1, green: 0.42, blue: 0.38, alpha: 1)
        }
    }

    private static func line(_ text: String, color: CGColor, bold: Bool) -> CTLine {
        let font = CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, 15, "zh-Hans" as CFString)
            ?? CTFontCreateWithName("Helvetica" as CFString, 15, nil)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color]
        let string = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)
        return CTLineCreateWithAttributedString(string!)
    }
}
