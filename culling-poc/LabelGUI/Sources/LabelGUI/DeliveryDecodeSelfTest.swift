import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 交付的解码，跑在 --delivery-selftest 里（CI 的「自检」步骤）：
/// - 转正解码（UprightDecode，优化分析 PP-02）：样片只有方向 1 / 6 / 8，这里造图 —— 带纹理的合成图编成 JPEG，
///   再只改方向标签（CGImageDestinationCopyImageSource，压缩数据一个字节不动）造出 1–8 八种方向；每种在整幅、正好
///   1/2、1/4、1/8 这几档和 ImageIO 带变换的结果逐字节比，还要核对真的走了新路。要重采样的尺寸、灰度 JPEG、PNG
///   要退回老路（结果当然也一样）。一张小图（816×544，所有档位）+ 一张相机大小的（4032×3024，整幅和一半：
///   大图 ImageIO 可能换硬件解码器）。
/// - 转正解码的调用点（PP-02 后一半）：检视器 1:1、适应视图大图、连拍挑选放大、拼图解码、MCP 的图各从自己的入口解
///   方向 6 / 8 的样张文件，和 ImageIO 带变换逐字节比、核对走了新路（UprightDecode.taken）。合影小脸那处（整幅）在
///   refineSmallFaces 里面、单独调不到：端到端靠 --analyze 的 layer1 逐字节比（交接里写了怎么造小脸样张）。
/// - 交付并发路数（DeliveryConcurrency，PP-01）：各个尺寸 / 锐化 / 色彩落到哪一档（含 Core Image 那档），16 核 128 GB、10 核 16 GB、
///   8 核 8 GB 各开几路；缩到一半以内和 RAW 跟以前一样。真导出的路数在 --export-jpeg / --watermark-batch 打的「并发:」。
enum DeliveryDecodeSelfTest {
    typealias Check = (Bool, String, String) -> Void

    /// `dir`：调用点那段写样张文件的地方（跑完删掉）。
    static func run(_ dir: URL, check: Check) {
        upright(check: check)
        callSites(dir, check: check)
        cameraColor(dir, check: check)
        concurrency(check: check)
    }

    // MARK: - 相机直出的 Adobe RGB

    private static func cameraColor(_ dir: URL, check: Check) {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        guard let base = texturedJPEG(width: 1600, height: 1200),
              (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else {
            check(false, "相机色彩：造不出样张 / 建不了目录", dir.path)
            return
        }
        func write(_ name: String, _ data: Data?) -> URL? {
            let url = dir.appendingPathComponent(name)
            guard let data, (try? data.write(to: url)) != nil else { return nil }
            return url
        }
        guard let adobe = write("adobe.jpg", cameraJPEG(base, colorSpace: 0xFFFF, interop: "R03")),
              let big = write("adobe-mm.jpg", cameraJPEG(base, colorSpace: 0xFFFF, interop: "R03", bigEndian: true)),
              let srgb = write("srgb.jpg", cameraJPEG(base, colorSpace: 1, interop: "R98")),
              let bare = write("bare.jpg", cameraJPEG(base, colorSpace: 0xFFFF, interop: nil)),
              let profiled = write("icc.jpg", cameraJPEG(base, colorSpace: 0xFFFF, interop: "R03", stripICC: false)) else {
            check(false, "相机色彩：写不出样张", dir.path)
            return
        }
        func assumed(_ url: URL) -> Bool {
            CGImageSourceCreateWithURL(url as CFURL, nil).map { CameraColor.assumed(url: url, source: $0) != nil } ?? false
        }
        check(assumed(adobe) && assumed(big), "相机色彩：没嵌 ICC、0xFFFF + R03 认作 Adobe RGB（大小端都行）", "")
        check(!assumed(srgb) && !assumed(bare) && !assumed(profiled),
              "相机色彩：sRGB 的、没有 R03 的、嵌了 ICC 的都照旧",
              "srgb=\(assumed(srgb)) 没有R03=\(assumed(bare)) 带ICC=\(assumed(profiled))")
        check(CameraColor.interopIndex(Data([0x49, 0x49, 42, 0, 0xFF, 0xFF, 0xFF, 0x7F])) == nil
              && CameraColor.interopIndex(Data([1, 2, 3])) == nil && CameraColor.interopIndex(Data()) == nil,
              "相机色彩：坏的 EXIF 读成「没有」、不崩", "")

        // 共用解码的各个入口：Adobe 那张带 Adobe RGB 标签，像素和 ImageIO 解的一样；sRGB 那张原样。
        let adobeName = CGColorSpace.adobeRGB1998 as String
        func cg(_ image: NSImage?) -> CGImage? { image?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        let sites: [(String, (URL) -> CGImage?)] = [
            ("看片大图 ThumbCache.decode", { cg(ThumbCache.decode(path: $0.path, maxPixel: 800)) }),
            ("1:1 FullResCache.load", { FullResCache.cache.removeObject(forKey: $0.path as NSString)
                                        return cg(FullResCache.load(path: $0.path)) }),
            ("拼图 CollageImages.decode", { CollageImages.decode(path: $0.path, maxPixel: 800) }),
            ("MCP LiveImages.thumbnail", { LiveImages.thumbnail($0.path, maxEdge: 800) }),
            ("水印 decodeUpright", { url in
                CGImageSourceCreateWithURL(url as CFURL, nil)
                    .flatMap { WatermarkEngine.decodeUpright($0, url: url, maxPixel: 800)?.image }
            }),
        ]
        var wrong: [String] = []
        for (label, decode) in sites {
            let a = decode(adobe)?.colorSpace?.name as String?
            let b = decode(srgb)?.colorSpace?.name as String?
            if a != adobeName { wrong.append("\(label)：Adobe 那张是 \(a ?? "解不出")") }
            if b == adobeName || b == nil { wrong.append("\(label)：sRGB 那张是 \(b ?? "解不出")") }
        }
        check(wrong.isEmpty, "相机色彩：拼图、水印、看片、MCP 的解码都认得出", wrong.joined(separator: "；"))

        // 分析：量指标的图不动（判决不变），写预览的那张认过色彩，预览里的像素真转换过。
        guard let loaded = ImageLoader.load(adobe), let plain = ImageLoader.load(srgb) else {
            check(false, "相机色彩：ImageLoader.load 解不出", "")
            return
        }
        let raw = CGImageSourceCreateWithURL(adobe as CFURL, nil).flatMap {
            UprightDecode.transformed($0, maxPixel: ImageLoader.analysisMaxPixel)
        }
        check(raw.map { sameImage($0, loaded.image) } ?? false,
              "相机色彩：分析量指标用的图和 ImageIO 解的一字节不差（判决不变）", "")
        check((loaded.display.colorSpace?.name as String?) == adobeName && plain.display === plain.image,
              "相机色彩：写预览用的那张认成 Adobe RGB，sRGB 的照片就是分析图本身", "")
        let previews = (adobe: dir.appendingPathComponent("p-adobe.jpg"), raw: dir.appendingPathComponent("p-raw.jpg"))
        guard ImageLoader.savePreview(loaded.display, to: previews.adobe),
              ImageLoader.savePreview(loaded.image, to: previews.raw) else {
            check(false, "相机色彩：预览写不出来", "")
            return
        }
        let converted = meanRGB(previews.adobe), untouched = meanRGB(previews.raw)
        let distance = zip(converted, untouched).map { abs($0 - $1) }.max() ?? 0
        check(distance >= 1.5, "相机色彩：Adobe 照片的预览转进了 sRGB（和不认色彩的那份颜色不一样）",
              String(format: "平均色差 %.1f", distance))

        // 旧版本分析过的场次（预览是按 sRGB 做的、layer1 里没有 preview_color）：重新分析时数值照旧复用，只重做预览。
        let shoot = dir.appendingPathComponent("shoot"), session = dir.appendingPathComponent("session")
        try? fm.createDirectory(at: shoot, withIntermediateDirectories: true)
        try? fm.createDirectory(at: session, withIntermediateDirectories: true)
        try? fm.copyItem(at: adobe, to: shoot.appendingPathComponent("DSCF0001.JPG"))
        let preview = session.appendingPathComponent("previews/DSCF0001.jpg")
        let layer1URL = session.appendingPathComponent("layer1_results.json")
        func rows() -> [[String: Any]] {
            let json = (try? Data(contentsOf: layer1URL)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
            return ((json as? [String: Any])?["results"] as? [[String: Any]]) ?? []
        }
        guard (try? AnalysisEngine.analyzeFolder(shoot, dataDir: session) { _ in }) != nil,
              var row = rows().first, let right = try? Data(contentsOf: preview),
              let data = try? Data(contentsOf: layer1URL),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            check(false, "相机色彩：样张分析不了", "")
            return
        }
        let marked = row["preview_color"] as? Bool == true
        row.removeValue(forKey: "preview_color")
        json["results"] = [row]
        try? (try? JSONSerialization.data(withJSONObject: json))?.write(to: layer1URL)
        try? fm.removeItem(at: preview)
        try? fm.copyItem(at: previews.raw, to: preview)
        let again = try? AnalysisEngine.analyzeFolder(shoot, dataDir: session) { _ in }
        let sharpness = rows().first?["sharpness"] as? Double
        check(marked && again?.reused == 1 && again?.analyzed == 0 && (try? Data(contentsOf: preview)) == right
              && sharpness == row["sharpness"] as? Double && rows().first?["preview_color"] as? Bool == true,
              "相机色彩：旧场次重新分析只把 Adobe 照片的预览重做成对的颜色，数值原样复用",
              "复用 \(again?.reused ?? -1) 分析 \(again?.analyzed ?? -1)")
    }

    /// 一张图画进 16×16 的 sRGB 画布后各通道的平均值。
    private static func meanRGB(_ url: URL) -> [Double] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return [] }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        guard let data = ctx.data else { return [] }
        let bytes = data.bindMemory(to: UInt8.self, capacity: 16 * 16 * 4)
        return (0..<3).map { channel in
            Double((0..<256).reduce(0) { $0 + Int(bytes[$1 * 4 + channel]) }) / 256
        }
    }

    /// 相机写的样子：去掉原来的 EXIF（`stripICC` 时连 ICC 一起），换上只带 ColorSpace 和互通索引的手写 APP1。
    private static func cameraJPEG(_ jpeg: Data, colorSpace: UInt16, interop: String?, bigEndian: Bool = false,
                                   stripICC: Bool = true) -> Data? {
        var bytes = [UInt8](jpeg)
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var kept: [UInt8] = []
        var i = 2
        var sawICC = false
        while i + 4 <= bytes.count, bytes[i] == 0xFF, bytes[i + 1] != 0xDA {
            let length = Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            guard i + 2 + length <= bytes.count else { return nil }
            let marker = bytes[i + 1]
            let segment = bytes[i..<i + 2 + length]
            if marker == 0xE2 { sawICC = true }
            if !(marker == 0xE1 || (stripICC && marker == 0xE2)) { kept += segment }
            i += 2 + length
        }
        // 要带 ICC、原图又没有：塞一段假的 ICC 头就够（认的时候只看有没有这一段）。
        if !stripICC, !sawICC {
            let payload = Array("ICC_PROFILE\0".utf8) + [1, 1]
            kept += [0xFF, 0xE2, 0, UInt8(payload.count + 2)] + payload
        }
        func word(_ v: Int, _ n: Int) -> [UInt8] {
            let little = (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) }
            return bigEndian ? little.reversed() : little
        }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: [UInt8]) -> [UInt8] {
            word(tag, 2) + word(type, 2) + word(count, 4) + value + [UInt8](repeating: 0, count: 4 - value.count)
        }
        var tiff: [UInt8] = Array((bigEndian ? "MM" : "II").utf8) + word(42, 2) + word(8, 4)
        let exifAt = 8 + 2 + 12 + 4
        tiff += word(1, 2) + entry(0x8769, 4, 1, word(exifAt, 4)) + word(0, 4)
        let exifCount = interop == nil ? 1 : 2
        let interopAt = exifAt + 2 + 12 * exifCount + 4
        tiff += word(exifCount, 2) + entry(0xA001, 3, 1, word(Int(colorSpace), 2))
        if interop != nil { tiff += entry(0xA005, 4, 1, word(interopAt, 4)) }
        tiff += word(0, 4)
        if let interop {
            tiff += word(1, 2) + entry(0x0001, 2, 4, Array(interop.utf8) + [0]) + word(0, 4)
        }
        let payload = Array("Exif\0\0".utf8) + tiff
        let app1: [UInt8] = [0xFF, 0xE1, UInt8((payload.count + 2) >> 8), UInt8((payload.count + 2) & 0xFF)] + payload
        bytes = [0xFF, 0xD8] + app1 + kept + bytes[i...]
        return Data(bytes)
    }

    // MARK: - 转正解码的调用点

    private static func callSites(_ dir: URL, check: Check) {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        guard let base = texturedJPEG(width: 4032, height: 3024),
              (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else {
            check(false, "转正解码：调用点造不出样张 / 建不了目录", dir.path)
            return
        }
        func cg(_ image: NSImage?) -> CGImage? { image?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        for orientation in [6, 8] {
            let url = dir.appendingPathComponent("o\(orientation).jpg")
            guard let data = retagged(base, orientation: orientation), (try? data.write(to: url)) != nil,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                check(false, "转正解码：调用点写不出方向 \(orientation) 的样张", url.path)
                continue
            }
            let path = url.path
            FullResCache.cache.removeObject(forKey: path as NSString)
            // （名字、maxPixel、该不该走新路、解码）：maxPixel 是那一处实际传给 ImageIO 的。
            let sites: [(String, Int, Bool, () -> CGImage?)] = [
                ("检视器 / 审片 1:1（FullResCache.load，整幅）", 20000, true, { cg(FullResCache.load(path: path)) }),
                ("适应视图大图（ThumbCache.decode，正好一半）", 2016, true, { cg(ThumbCache.decode(path: path, maxPixel: 2016)) }),
                ("适应视图大图（ThumbCache.decode，要重采样的 1000 照旧 ImageIO）", 1000, false,
                 { cg(ThumbCache.decode(path: path, maxPixel: 1000)) }),
                ("拼图解码（CollageImages.decode，整幅）", 4032, true, { CollageImages.decode(path: path, maxPixel: 4032) }),
                ("拼图解码（CollageImages.decode，1/4）", 1008, true, { CollageImages.decode(path: path, maxPixel: 1008) }),
                ("MCP 的图（LiveImages.thumbnail，整幅）", 4032, true, { LiveImages.thumbnail(path, maxEdge: 4032) }),
            ]
            var wrong: [String] = []
            for (label, maxPixel, shouldTake, decode) in sites {
                let before = UprightDecode.taken.value
                let got = decode()
                let took = UprightDecode.taken.value > before
                guard let got, let want = UprightDecode.transformed(source, maxPixel: maxPixel) else {
                    wrong.append(label + " 解不出")
                    continue
                }
                if !sameImage(want, got) || got.width > got.height { wrong.append(label + " 和 ImageIO 不一样") }
                if took != shouldTake { wrong.append(label + (took ? " 不该走新路" : " 没走新路")) }
            }
            // 连拍挑选放大：解整幅、按脸裁、另画一份。拿 ImageIO 带变换的整幅按同一块裁，两边画进同一种位图再比。
            CompareZoom.cache.removeAllObjects()
            FullResCache.cache.removeObject(forKey: path as NSString)
            let bbox = [0.40, 0.30, 0.55, 0.42]
            let item = BatchItem(
                id: "o\(orientation)", previewPath: "", rawPath: path, decodePath: path, sharpness: 0, worstClipPct: 0,
                eyeClosed: nil, faceQuality: nil, faceCount: 1, faceBbox: bbox, faceAreaPct: nil, faces: [],
                burstGroup: 0, expressionScore: nil, vlmReject: false, vlmCompositionIssues: [], vlmReason: nil,
                appealClosedEyes: nil, appealSubjectSharp: nil, appealIntentionalExposure: nil, appealReason: nil,
                exif: nil, horizonDeg: nil)
            let before = UprightDecode.taken.value
            let crop = CompareZoom.crop(item)
            let took = UprightDecode.taken.value > before
            let label = "连拍挑选放大（CompareZoom.crop，整幅）"
            if let crop, let full = UprightDecode.transformed(source, maxPixel: 20000) {
                let rect = CompareZoom.region(faces: [bbox], width: full.width, height: full.height)
                let want = full.cropping(to: rect).flatMap(redraw)
                let got = cg(crop.image).flatMap(redraw)
                var same = false
                if let want, let got { same = sameImage(want, got) }
                if crop.fullSize != CGSize(width: full.width, height: full.height) || crop.rect != rect {
                    wrong.append(label + " 整幅 \(crop.fullSize) / 裁块 \(crop.rect) 不对")
                }
                if !same { wrong.append(label + " 和 ImageIO 不一样") }
                if !took { wrong.append(label + " 没走新路") }
            } else {
                wrong.append(label + " 解不出")
            }
            FullResCache.cache.removeObject(forKey: path as NSString)
            CompareZoom.cache.removeAllObjects()
            check(wrong.isEmpty,
                  "转正解码：调用点（方向 \(orientation)，4032×3024）检视器 1:1、适应视图、连拍挑选放大、拼图、MCP 都和 ImageIO 带变换逐字节一样，整除档走了新路",
                  wrong.joined(separator: "，"))
        }
    }

    /// 画进一张新的 sRGB RGBX 位图（连拍挑选放大的裁块是另画的一份，两边过同一道再比）。
    private static func redraw(_ image: CGImage) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    // MARK: - 并发路数

    private static func concurrency(check: Check) {
        typealias C = DeliveryConcurrency
        let gb: UInt64 = 1 << 30
        let fuji = 7728 * 5152  // 4000 万像素
        // 7728×5152 横拍 / 5152×7728 竖拍：尺寸、锐化、色彩 → 哪一档。
        func lane(_ w: Int, _ h: Int, _ size: DeliverySize, _ sharpen: DeliverySharpen = .standard,
                  streams: Bool = true, raw: Bool = false) -> C.Path {
            C.path(width: w, height: h, raw: raw, longEdge: size.longEdgeCap(width: Double(w), height: Double(h)),
                   sharpen: sharpen, streamsOriginal: streams)
        }
        let lanes: [(C.Path, C.Path, String)] = [
            (lane(7728, 5152, .original), .streaming, "原尺寸保留色彩 → 边解边编"),
            (lane(7728, 5152, .original, streams: false), .fullDecode(pixels: fuji), "原尺寸转 sRGB / 水印 → 整幅"),
            (lane(5152, 7728, .long(4096)), .coreImage(pixels: fuji), "长边 4096 + 锐化（先解到 6144 > 一半）→ 整幅 + Core Image"),
            (lane(5152, 7728, .long(4096), .off), .fullDecode(pixels: fuji), "长边 4096 不锐化（4096 > 3864）→ 整幅"),
            (lane(5152, 7728, .long(2048)), .hardwareBound, "长边 2048 + 锐化（3072）→ 硬件解码器"),
            (lane(5152, 7728, .long(2576)), .hardwareBound, "长边 2576 + 锐化（正好 3864 = 一半）→ 硬件解码器"),
            (lane(5152, 7728, .box(1080, 1440)), .hardwareBound, "小红书 → 硬件解码器"),
            (lane(5152, 7728, .long(9000)), .fullDecode(pixels: fuji), "长边比原图大（不缩，整幅解）→ 整幅"),
            (lane(7728, 5152, .original, raw: true), .raw, "RAW → 照旧"),
        ]
        let wrongLanes = lanes.filter { $0.0 != $0.1 }.map { "\($0.2)：\($0.0.label)" }
        check(wrongLanes.isEmpty, "并发：尺寸 / 锐化 / 色彩落到哪一档（\(lanes.count) 种）", wrongLanes.joined(separator: "；"))

        let counts: [(Int, Int, String)] = [
            (C.workers(.streaming, cores: 16, memory: 128 * gb), 14, "16 核 原尺寸：核数 − 2"),
            (C.workers(.fullDecode(pixels: fuji), cores: 16, memory: 128 * gb), 14, "16 核 128 GB 整幅 40 MP：核数 − 2"),
            (C.workers(.fullDecode(pixels: 102_000_000), cores: 16, memory: 128 * gb), 14, "16 核 128 GB 整幅 1 亿像素"),
            (C.workers(.fullDecode(pixels: fuji), cores: 10, memory: 16 * gb), 5, "10 核 16 GB 整幅 40 MP：按内存 5 路"),
            (C.workers(.fullDecode(pixels: fuji), cores: 8, memory: 8 * gb), 2, "8 核 8 GB 整幅 40 MP：2 路"),
            (C.workers(.streaming, cores: 8, memory: 8 * gb), 6, "8 核 原尺寸：6 路"),
            (C.workers(.coreImage(pixels: fuji), cores: 16, memory: 128 * gb), 6, "16 核 128 GB 整幅 + Core Image：最多 6 路"),
            (C.workers(.coreImage(pixels: fuji), cores: 10, memory: 16 * gb), 5, "10 核 16 GB 整幅 + Core Image：按内存 5 路"),
            (C.workers(.hardwareBound, cores: 16, memory: 128 * gb), 4, "16 核 缩到一半以内：照旧 4 路"),
            (C.workers(.raw, cores: 16, memory: 128 * gb), 4, "16 核 RAW：照旧 4 路"),
            (C.workers(.hardwareBound, cores: 8, memory: 8 * gb), 2, "8 核 缩到一半以内：照旧 2 路"),
            (C.workers(.streaming, cores: 4, memory: 8 * gb), 2, "4 核 原尺寸：不少于 2 路"),
        ]
        let wrongCounts = counts.filter { $0.0 != $0.1 }.map { "\($0.2) 开了 \($0.0)" }
        check(wrongCounts.isEmpty, "并发：路数按核数和内存（\(counts.count) 种机器 / 路子）", wrongCounts.joined(separator: "；"))
    }

    // MARK: - 转正解码

    private static func upright(check: Check) {
        let names = ["", "原样", "左右翻", "转 180°", "上下翻", "转置", "顺时针 90°", "反转置", "逆时针 90°"]
        let cases: [(w: Int, h: Int, tiers: [Int], offTiers: [Int])] = [
            (816, 544, [20000, 816, 408, 204, 102], [600, 407, 815, 750]),
            (4032, 3024, [20000, 2016], [3000]),
        ]
        for (w, h, tiers, offTiers) in cases {
            guard let base = texturedJPEG(width: w, height: h) else {
                check(false, "转正解码：造不出 \(w)×\(h) 的测试 JPEG", "")
                continue
            }
            var mismatched: [String] = []
            var notTaken: [String] = []
            var wrongTaken: [String] = []
            for orientation in 1...8 {
                guard let data = retagged(base, orientation: orientation),
                      let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                    mismatched.append("方向 \(orientation) 造不出")
                    continue
                }
                for maxPixel in tiers + offTiers {
                    let label = "方向 \(orientation)（\(names[orientation])）@\(maxPixel)"
                    guard let old = UprightDecode.transformed(source, maxPixel: maxPixel),
                          let new = UprightDecode.pixels(source, maxPixel: maxPixel) else {
                        mismatched.append(label + " 解不出")
                        continue
                    }
                    if !sameImage(old, new) { mismatched.append(label) }
                    let took = UprightDecode.rotated(source, maxPixel: maxPixel) != nil
                    let shouldTake = orientation != 1 && tiers.contains(maxPixel)
                    if shouldTake && !took { notTaken.append(label) }
                    if !shouldTake && took { wrongTaken.append(label) }
                }
            }
            let size = "\(w)×\(h)"
            check(mismatched.isEmpty,
                  "转正解码 \(size)：八种方向 × 整幅 / 1/2 / 1/4 / 1/8 和要重采样的几档，都和 ImageIO 带变换逐字节一样",
                  mismatched.prefix(4).joined(separator: "，"))
            check(notTaken.isEmpty,
                  "转正解码 \(size)：方向 2–8 在整幅和 DCT 整除档真的走了 vImage（不然上面那条等于没测）",
                  notTaken.prefix(4).joined(separator: "，"))
            check(wrongTaken.isEmpty,
                  "转正解码 \(size)：方向 1、要重采样的尺寸（\(offTiers.map(String.init).joined(separator: " / "))）照旧走 ImageIO",
                  wrongTaken.prefix(4).joined(separator: "，"))
        }

        // 灰度 JPEG、PNG 带方向：不走新路，结果和 ImageIO 一样。
        for (label, type, gray) in [("灰度 JPEG", UTType.jpeg, true), ("PNG", UTType.png, false)] {
            guard let image = texturedImage(width: 408, height: 272, gray: gray),
                  let data = encode(image, type: type, orientation: 6),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let old = UprightDecode.transformed(source, maxPixel: 20000),
                  let new = UprightDecode.pixels(source, maxPixel: 20000) else {
                check(false, "转正解码：\(label) 造不出 / 解不出", "")
                continue
            }
            check(UprightDecode.rotated(source, maxPixel: 20000) == nil && sameImage(old, new),
                  "转正解码：\(label)（方向 6、整幅）退回 ImageIO，结果一样", "\(new.width)×\(new.height)")
        }

        let exact: [((Int, Int, Int), String?)] = [
            ((7728, 5152, 20000), "7728×5152"), ((7728, 5152, 7728), "7728×5152"), ((7728, 5152, 3864), "3864×2576"),
            ((7728, 5152, 1932), "1932×1288"), ((7728, 5152, 966), "966×644"), ((7728, 5152, 483), nil),
            ((7728, 5152, 3072), nil), ((7728, 5152, 5000), nil), ((7728, 5152, 7727), nil),
            ((6001, 4001, 3000), nil), ((6001, 4001, 6001), "6001×4001"), ((5152, 7728, 3864), "2576×3864"),
        ]
        let wrong = exact.filter { item, want in
            let got = UprightDecode.exactDecodeSize(width: item.0, height: item.1, maxPixel: item.2).map { "\($0.width)×\($0.height)" }
            return got != want
        }.map { "\($0.0.0)×\($0.0.1)@\($0.0.2)" }
        check(wrong.isEmpty, "转正解码：走新路的尺寸只有整幅和两边都整除的 1/2、1/4、1/8（3072 / 5000 / 差一个像素的都不算）",
              wrong.joined(separator: "，"))
    }

    /// 两张图宽高、像素格式一样，每行有效像素逐字节一样（行尾对齐的填充不比）。
    static func sameImage(_ a: CGImage, _ b: CGImage) -> Bool {
        guard a.width == b.width, a.height == b.height, a.bitsPerPixel == b.bitsPerPixel,
              a.bitsPerComponent == b.bitsPerComponent, a.bitmapInfo == b.bitmapInfo,
              a.colorSpace?.name == b.colorSpace?.name,
              let da = a.dataProvider?.data, let db = b.dataProvider?.data,
              let pa = CFDataGetBytePtr(da), let pb = CFDataGetBytePtr(db) else { return false }
        let row = a.width * a.bitsPerPixel / 8
        for y in 0..<a.height where memcmp(pa + y * a.bytesPerRow, pb + y * b.bytesPerRow, row) != 0 { return false }
        return true
    }

    /// 带纹理的合成图：平滑的色块（转错方向、采样换了都看得出）+ 细斜线和逐像素的噪点（高频，重采样一变就不一样）。
    static func texturedImage(width: Int, height: Int, gray: Bool = false) -> CGImage? {
        let space = gray ? CGColorSpaceCreateDeviceGray() : CGColorSpace(name: CGColorSpace.sRGB)!
        let info = gray ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: info) else { return nil }
        // 小块随机色放大画满（平滑插值），定种子的 LCG，每次一样。
        let cw = 24, ch = 16
        var seed: UInt32 = 0x2545F491
        func next() -> UInt8 { seed = seed &* 1_664_525 &+ 1_013_904_223; return UInt8(truncatingIfNeeded: seed >> 24) }
        let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
        if let cells = CGContext(data: nil, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw * 4,
                                 space: rgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
           let cellBytes = cells.data?.bindMemory(to: UInt8.self, capacity: cw * ch * 4) {
            for i in 0..<(cw * ch * 4) { cellBytes[i] = next() }
            if let small = cells.makeImage() {
                ctx.interpolationQuality = .high
                ctx.draw(small, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        // 左上角一块实心（方向转错一眼就不一样）、细斜线。
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: height - height / 5, width: width / 7, height: height / 5))
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))
        ctx.setLineWidth(1)
        var x = -height
        while x < width {
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x + height, y: height))
            x += 7
        }
        ctx.strokePath()
        guard let data = ctx.data else { return ctx.makeImage() }
        // 逐像素加一点噪点（±12）：JPEG 量化后还留着高频。
        let bytes = data.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * height)
        let step = gray ? 1 : 4
        for y in 0..<height {
            let row = bytes + y * ctx.bytesPerRow
            for i in stride(from: 0, to: width * step, by: 1) where gray || i % 4 != 3 {
                let n = Int(next() % 25) - 12
                row[i] = UInt8(clamping: Int(row[i]) + n)
            }
        }
        return ctx.makeImage()
    }

    static func encode(_ image: CGImage, type: UTType, orientation: Int) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyOrientation: orientation,
                                                 kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    private static func texturedJPEG(width: Int, height: Int) -> Data? {
        texturedImage(width: width, height: height).flatMap { encode($0, type: .jpeg, orientation: 1) }
    }

    /// 只改方向标签（压缩数据原样拷）。
    private static func retagged(_ jpeg: Data, orientation: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        var error: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(dest, source, [kCGImageDestinationOrientation: orientation] as CFDictionary,
                                                &error) else { return nil }
        guard let check = CGImageSourceCreateWithData(out, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(check, 0, nil) as? [CFString: Any],
              (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1 == orientation else { return nil }
        return out as Data
    }
}
