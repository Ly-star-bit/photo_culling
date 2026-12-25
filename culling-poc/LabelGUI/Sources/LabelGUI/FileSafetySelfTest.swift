import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

/// 文件安全自检（2026-11 全项目审查 S08 / S09 / S10 / S17）：LABELGUI_DATA_DIR=<临时目录> LabelGUI --files-selftest
/// 在数据目录里造几场假的拍摄（小文件 + 手写的 manifest / layer1，不用跑分析），逐条断言、打 PASS / FAIL：
///   - XMP：「XMP 待更新」只写改了的那几张，别的 sidecar 一个不换（LR 里改过的星级不被盖回去）；全部重写时内容没变的不重写。
///   - 同名不同格式共用一个 .xmp：整组不写、单独点名、不记成已同步；移废片时共用的 .xmp 全移走才带走；
///     MCP 概览单独报（shared_sidecar_count、xmp_shared_sidecar），不算进叫用户去点「XMP 待更新」的 xmp_stale。
///   - DNG / JPG 写完提醒 LR 不读旁边的 .xmp。
///   - 废片移到废纸篓默认跳过拼图页、印样帧（放不下的也算）、存好的方案里用到的，只在托盘里的照常移
///     （和 app 同一个 AppModel.make 接线；只算要移哪些，不真的往废纸篓里放）。
///   - 分析以后同一个路径换了别的照片：移废片逐张核对、对不上的不动并点名，原地改过大小的照移；重新分析以后内存里的
///     旧改判也拿掉（不会被下一次存盘写回去）。RAW+JPG 里 JPG 坏了：按 RAW 判废的连坏 JPG 一起移；老版本按坏 JPG
///     判的不移。移废片用假的「废纸篓」（BatchStore.trashMover），不碰真的。
///   - 高 ISO RAW 复制：子文件夹里同名的另存 -2（大小不同、大小相同都不互相顶掉），只复制 RAW，重跑不重复，
///     旧版中断留下的半截文件不删、点名；同一块 APFS 盘上是克隆（APFS 的内容 id 和原片一样）；克隆不了的流式复制，
///     开工前查剩余空间（不够就一个都不复制、已经复制好的不算），复制到一半盘满了就停、点名没复制的。
/// 只写数据目录；退出前删掉造出来的照片文件夹。
@MainActor
enum FileSafetySelfTest {
    private static var failures = 0

    private static func check(_ ok: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
        if ok {
            print("PASS " + what)
        } else {
            failures += 1
            let extra = detail()
            print("FAIL " + what + (extra.isEmpty ? "" : "（" + extra + "）"))
        }
    }

    static func run() -> Never {
        // 和别的写数据目录的入口同一道闸：没设、或者设了但指到真实数据目录（符号链接、大小写不同、结尾斜杠）都退出码 2 ——
        // 下面会往数据目录的 sessions/ 里造 5 场假拍摄、改最近场次。
        CollageCLI.requireIsolatedDataDir("--files-selftest", "会在数据目录里造假的拍摄、写 .xmp、复制文件")
        let root = appDataDir.appendingPathComponent("files-selftest-" + String(UUID().uuidString.prefix(8)))
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        xmpIncremental(root.appendingPathComponent("xmp"))
        sharedSidecar(root.appendingPathComponent("shared"))
        lightroomFormats(root.appendingPathComponent("lr"))
        collageGuard(root.appendingPathComponent("collage"))
        highISO(root.appendingPathComponent("iso"))
        highISOSpace(root.appendingPathComponent("iso-space"))
        replacedFiles(root.appendingPathComponent("replaced"))
        replacedThenReanalyzed(root.appendingPathComponent("reanalyze"))
        try? FileManager.default.removeItem(at: root)
        print(failures == 0 ? "文件安全自检：全部通过" : "文件安全自检：\(failures) 条失败")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: - 造一场假的拍摄

    /// 一张假照片：`raw` / `decode` 是相对拍摄文件夹的路径（decode 不给 = 单文件）。
    struct Fake {
        let id: String
        let raw: String
        var decode: String?
        var iso = 400
        /// 原图的内容（不给 = 按 id 编一段）。
        var content: Data?
        /// 原图写成一张解得开的小 JPEG（拼图要读尺寸）。
        var jpeg = false
    }

    /// 照片文件写进 `dir`，manifest / layer1 写进这一场的场次目录，返回打开了这一场的 store。
    /// 每张隔一分钟、各自一组：不成连拍，判决只看下面手动设的。
    static func makeShoot(_ dir: URL, _ photos: [Fake]) -> BatchStore {
        writeShoot(dir, photos)
        let store = BatchStore(dataDir: appDataDir, pythonRoot: appConfig.resolvedPythonRoot(dataDir: appDataDir))
        store.switchSession(to: dir)
        return store
    }

    /// 只写照片文件和场次 JSON（打开交给调用方：AppModel 那一路要用它自己的 store）。
    /// `withoutResults`：manifest 的 photos_without_results 另记这几个 id（解不开 / 取消时没轮到的，没进网格，EC-01）。
    static func writeShoot(_ dir: URL, _ photos: [Fake], withoutResults: [String] = []) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var manifest: [[String: Any]] = []
        var layer1: [[String: Any]] = []
        for (i, photo) in photos.enumerated() {
            let raw = dir.appendingPathComponent(photo.raw)
            try? fm.createDirectory(at: raw.deletingLastPathComponent(), withIntermediateDirectories: true)
            let content = photo.jpeg ? tinyJPEG() : photo.content ?? Data(("RAW " + photo.id + String(repeating: ".", count: 64 + i)).utf8)
            try? content.write(to: raw)
            var decodePath = raw.path
            if let decode = photo.decode {
                let url = dir.appendingPathComponent(decode)
                try? Data(("JPG " + photo.id).utf8).write(to: url)
                decodePath = url.path
            }
            let minute = String(format: "%02d", i % 60)
            manifest.append([
                "id": photo.id, "raw_path": raw.path, "decode_path": decodePath,
                "preview_path": "previews/\(photo.id).jpg", "capture_time": "2026-03-21T10:\(minute):00",
                "camera": "X-T50", "body_serial": "", "exif": ["iso": photo.iso],
            ])
            layer1.append([
                "id": photo.id, "sharpness": 90.0, "burst_group": i + 1, "face_found": false, "face_count": 0,
                "highlight_clip_pct": 0.0, "shadow_clip_pct": 0.0, "frame_luma": 128, "frame_luma_p99": 220,
            ])
        }
        let session = appDataDir.appendingPathComponent("sessions/" + BatchStore.sessionKey(for: dir))
        try? fm.createDirectory(at: session, withIntermediateDirectories: true)
        var m: [String: Any] = ["photo_dir": dir.path, "photos": manifest]
        if !withoutResults.isEmpty {
            m["photos_without_results"] = withoutResults.map { id -> [String: Any] in
                ["id": id, "raw_path": dir.appendingPathComponent(id + ".JPG").path]
            }
        }
        let l: [String: Any] = ["analysis_version": 2, "engine": "native", "results": layer1]
        for (name, json) in [("manifest.json", m), ("layer1_results.json", l)] {
            if let data = try? JSONSerialization.data(withJSONObject: json) {
                try? data.write(to: session.appendingPathComponent(name))
            }
        }
    }

    /// 带 EXIF 拍摄时间的一张小 JPEG（`width` 不同 = 大小不同）。
    static func datedJPEG(_ url: URL, time: String, width: Int = 48) {
        let data = NSMutableData()
        guard let ctx = CGContext(data: nil, width: width, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        for x in 0..<width {
            ctx.setFillColor(CGColor(red: Double(x % 7) / 7, green: Double(x % 5) / 5, blue: 0.4, alpha: 1))
            ctx.fill(CGRect(x: x, y: 0, width: 1, height: 32))
        }
        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        let exif: [CFString: Any] = [kCGImagePropertyExifDateTimeOriginal: time]
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyExifDictionary: exif] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return }
        try? (data as Data).write(to: url)
    }

    /// 分析以后换了文件 / JPG 坏了：移废片动哪些（手写 manifest / layer1，带上分析时记的大小、时间）。
    private static func replacedFiles(_ dir: URL) {
        print("== 移废片前逐张核对")
        let fm = FileManager.default
        let bin = dir.appendingPathComponent("假废纸篓")
        let shoot = dir.appendingPathComponent("拍摄")
        try? fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try? fm.createDirectory(at: shoot, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { shoot.appendingPathComponent(name) }
        datedJPEG(file("A.JPG"), time: "2026:03:21 10:00:00")
        datedJPEG(file("B.JPG"), time: "2026:03:21 10:01:00")
        try? Data(String(repeating: "R", count: 500).utf8).write(to: file("P.DNG"))
        try? Data().write(to: file("P.JPG"))                              // RAW 配的 JPG 是空的，按 RAW 判的
        try? Data(String(repeating: "Q", count: 500).utf8).write(to: file("Q.RAF"))
        datedJPEG(file("Q.JPG"), time: "2026:03:21 10:03:00")             // 老版本按坏 JPG 判的

        var manifest: [[String: Any]] = []
        var layer1: [[String: Any]] = []
        let rows: [(id: String, raw: String, decode: String, broken: String?, time: String)] = [
            ("A", "A.JPG", "A.JPG", nil, "2026-03-21T10:00:00"), ("B", "B.JPG", "B.JPG", nil, "2026-03-21T10:01:00"),
            ("P", "P.DNG", "P.DNG", "P.JPG", "2026-03-21T10:02:00"), ("Q", "Q.RAF", "Q.JPG", nil, "2026-03-21T10:03:00"),
        ]
        for (i, row) in rows.enumerated() {
            var m: [String: Any] = ["id": row.id, "raw_path": file(row.raw).path, "decode_path": file(row.decode).path,
                                    "preview_path": "previews/\(row.id).jpg", "capture_time": row.time,
                                    "camera": "X-T50", "body_serial": "", "exif": ["iso": 400]]
            var l: [String: Any] = ["id": row.id, "sharpness": 90.0, "burst_group": i + 1, "face_found": false,
                                    "face_count": 0, "highlight_clip_pct": 0.0, "shadow_clip_pct": 0.0,
                                    "frame_luma": 128, "frame_luma_p99": 220, "file_corrupt": row.id == "Q"]
            if let stamp = ImageLoader.FileStamp.of(file(row.decode)) {
                l["src_size"] = stamp.size
                l["src_mtime"] = stamp.mtime
            }
            if let broken = row.broken, let stamp = ImageLoader.FileStamp.of(file(broken)) {
                m["broken_jpg_path"] = file(broken).path
                l["broken_jpg_size"] = stamp.size
                l["broken_jpg_mtime"] = stamp.mtime
            }
            manifest.append(m)
            layer1.append(l)
        }
        let session = appDataDir.appendingPathComponent("sessions/" + BatchStore.sessionKey(for: shoot))
        try? fm.createDirectory(at: session, withIntermediateDirectories: true)
        for (name, json) in [("manifest.json", ["photo_dir": shoot.path, "photos": manifest] as [String: Any]),
                             ("layer1_results.json", ["analysis_version": 4, "engine": "native", "results": layer1])] {
            try? JSONSerialization.data(withJSONObject: json).write(to: session.appendingPathComponent(name))
        }
        let store = BatchStore(dataDir: appDataDir, pythonRoot: appConfig.resolvedPythonRoot(dataDir: appDataDir))
        store.trashMover = { url in
            try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent(url.lastPathComponent))
        }
        store.switchSession(to: shoot)
        for id in ["A", "B", "P"] { store.setOverride(id, .reject) }
        check(store.items.first { $0.id == "Q" }?.verdict == .reject, "老版本按坏 JPG 判的那张在网格里是废片")

        // 分析以后：A 换成了另一张同名的（时间、大小都不同），B 原地存回（大小变、时间不变）。
        datedJPEG(file("A.JPG"), time: "2026:04:02 09:00:00", width: 200)
        datedJPEG(file("B.JPG"), time: "2026:03:21 10:01:00", width: 300)
        store.trashRejects()
        wait(store)
        func inBin(_ name: String) -> Bool { fm.fileExists(atPath: bin.appendingPathComponent(name).path) }
        func there(_ name: String) -> Bool { fm.fileExists(atPath: file(name).path) }
        let note = store.lastError ?? ""
        check(there("A.JPG") && !inBin("A.JPG") && store.items.contains { $0.id == "A" },
              "换过的那张没移，还在网格里", note)
        check(note.contains("和分析时不是同一个文件") && note.contains("A"), "状态栏点名换过的那张", note)
        check(inBin("B.JPG"), "原地存回过（大小变、拍摄时间没变）的照移", note)
        check(inBin("P.DNG") && inBin("P.JPG"), "按 RAW 判废的：RAW 和坏掉的 JPG 一起移", note)
        check(there("Q.RAF") && there("Q.JPG") && note.contains("RAW 还没看过"), "老版本按坏 JPG 判的不移、说清楚", note)
        let after = (try? Data(contentsOf: session.appendingPathComponent("manifest.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let gone = (after?["photos_gone"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }.sorted()
        check(gone == ["B", "P"], "移走的记进 photos_gone（下次同名的新照片核对得出来）", "\(gone)")
    }

    /// 界面那一路：改过判以后同一个路径换了照片，重新分析——内存里的旧改判也得拿掉，不然下一次存盘又写回去。
    private static func replacedThenReanalyzed(_ dir: URL) {
        print("== 换了照片以后重新分析（界面）")
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        datedJPEG(dir.appendingPathComponent("A.JPG"), time: "2026:03:21 10:00:00")
        datedJPEG(dir.appendingPathComponent("B.JPG"), time: "2026:03:21 10:05:00")
        let store = BatchStore(dataDir: appDataDir, pythonRoot: appConfig.resolvedPythonRoot(dataDir: appDataDir))
        store.switchSession(to: dir)
        store.runAnalysis()
        wait(store)
        store.setOverride("A", .pick)
        store.setOverride("B", .pick)
        datedJPEG(dir.appendingPathComponent("A.JPG"), time: "2026:04:02 09:00:00", width: 200)
        store.runAnalysis()
        wait(store)
        check(store.overrides["A"] == nil && store.overrides["B"] == .pick, "内存里：换掉的 A 没有旧改判，B 的还在",
              "\(store.overrides)")
        store.setOverride("B", .usable)
        let url = store.sessionDir.appendingPathComponent("overrides.json")
        let saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        check(saved["A"] == nil && saved["B"] != nil, "再存一次盘上也没有 A 的旧改判", "\(saved)")
        check(store.dataNotice?.contains("换过的新照片") == true && store.dataNotice?.contains("replaced-") == true,
              "提示里说了几张、旧记录备份在哪", store.dataNotice ?? "nil")
    }

    /// 48×32 的一张纯色 JPEG。
    static func tinyJPEG() -> Data {
        let data = NSMutableData()
        guard let ctx = CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return Data() }
        ctx.setFillColor(CGColor(red: 0.6, green: 0.5, blue: 0.4, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    /// 转主线程 run loop 直到条件成立（拼图读照片、排版都在后台）。
    @discardableResult
    static func waitUntil(_ timeout: Double = 30, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return true
    }

    static func wait(_ store: BatchStore, timeout: Double = 60) {
        let deadline = Date().addingTimeInterval(timeout)
        while store.isRunning && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    static func xmp(_ dir: URL, _ stem: String) -> URL { dir.appendingPathComponent(stem + ".xmp") }

    /// 文件的 inode：原子写是「写临时文件再改名」，重写过就换了一个。
    static func inode(_ url: URL) -> UInt64? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    /// 这一场每张照片旁边 .xmp 的 inode（没有 sidecar 的不在里面）。
    static func sidecarInodes(_ items: [BatchItem]) -> [String: UInt64] {
        var out: [String: UInt64] = [:]
        for item in items {
            let url = URL(fileURLWithPath: item.rawPath).deletingPathExtension().appendingPathExtension("xmp")
            if let n = inode(url) { out[url.path] = n }
        }
        return out
    }

    /// ImageIO 读出来的 xmp:Rating（自己的模板和合并过的写法不一样，按值比）。
    static func rating(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let meta = CGImageMetadataCreateFromXMPData(data as CFData),
           let tag = CGImageMetadataCopyTagWithPath(meta, nil, "xmp:Rating" as CFString),
           let value = CGImageMetadataTagCopyValue(tag) as? String {
            return value
        }
        // CI 的 macOS 15 上 ImageIO 读不出本工具自己那份模板里的 xmp:Rating（本机 macOS 26 读得出；app 认自己的 sidecar 靠
        // 字符串、不靠 ImageIO，LR / C1 自己解析 XML）：退回按文字找属性写法 xmp:Rating="N" 或元素写法 <xmp:Rating>N</xmp:Rating>
        let text = String(decoding: data, as: UTF8.self)
        for pattern in [#"xmp:Rating="(-?\d+)""#, #"<xmp:Rating>(-?\d+)</xmp:Rating>"#] {
            if let r = text.range(of: pattern, options: .regularExpression) {
                return String(text[r]).components(separatedBy: CharacterSet(charactersIn: "-0123456789").inverted)
                    .first { !$0.isEmpty && $0 != "-" }
            }
        }
        return nil
    }

    /// 核对失败时带上文件开头，看得出写进去的到底是什么。
    static func head(_ url: URL) -> String {
        String(((try? String(contentsOf: url, encoding: .utf8)) ?? "（读不出）").prefix(400))
    }

    /// Lightroom 写的那种 sidecar：带调色参数，xmptk 是 Adobe 的。
    static func lightroomSidecar(rating: Int) -> Data {
        Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Adobe XMP Core 7.0-c000 1.000000, 0000/00/00-00:00:00">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
           xmp:Rating="\(rating)"
           crs:Exposure2012="+0.35"
           crs:Temperature="5200">
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """.utf8)
    }

    // MARK: - S17 只写改了的

    private static func xmpIncremental(_ dir: URL) {
        print("== XMP：只写改了的 / 全部重写不白改文件")
        let store = makeShoot(dir, ["p1", "p2", "p3", "p4"].map { Fake(id: $0, raw: $0 + ".ARW") })
        store.setOverride("p1", .pick)
        store.setOverride("p2", .usable)
        store.setOverride("p3", .usable)
        store.setOverride("p4", .reject)
        // p3 旁边原来就有 Lightroom 的 sidecar（带调色）：第一次写只合并星级。
        try? lightroomSidecar(rating: 2).write(to: xmp(dir, "p3"))
        store.exportXMP(.all)
        wait(store)
        let all = ["p1", "p2", "p3", "p4"].map { xmp(dir, $0) }
        check(all.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "第一次写：4 张都有 .xmp", store.progressText)
        let p3Merged = (try? String(contentsOf: xmp(dir, "p3"), encoding: .utf8)) ?? ""
        check(p3Merged.contains("Exposure2012") && rating(xmp(dir, "p3")) == "3", "LR 的 sidecar 只合并了星级、调色还在")
        check(store.xmpStaleCount == 0, "写完 XMP 过期 0 张", "\(store.xmpStaleCount)")

        // 之后在 LR 里把 p3 改成 1 星（LR 重写了它的 sidecar）；这边只改了 p1。
        let lrEdited = lightroomSidecar(rating: 1)
        try? lrEdited.write(to: xmp(dir, "p3"))
        store.setOverride("p1", .usable)
        check(store.xmpStaleCount == 1, "改 1 张：XMP 过期 1 张", "\(store.xmpStaleCount)")
        let before = sidecarInodes(store.items)
        store.exportXMP(.changed)
        wait(store)
        let after = sidecarInodes(store.items)
        let touched = after.filter { before[$0.key] != $0.value }.map { URL(fileURLWithPath: $0.key).lastPathComponent }
        check(touched == ["p1.xmp"], "只写改了的：只换了 p1.xmp", touched.sorted().joined(separator: ","))
        check(rating(xmp(dir, "p1")) == "3", "p1.xmp 是新的星级（可用 3 星）", (rating(xmp(dir, "p1")) ?? "-") + " · " + head(xmp(dir, "p1")))
        check((try? Data(contentsOf: xmp(dir, "p3"))) == lrEdited, "LR 里改的 p3 一个字节没动（没被盖回 3 星）")
        check(store.progressText.contains("其余 3 张没动"), "完成提示按实际张数", store.progressText)
        check(store.xmpStaleCount == 0, "写完 XMP 过期 0 张", "\(store.xmpStaleCount)")

        // 菜单「全部重写 XMP」：自己的 sidecar 内容没变的不重写（修改时间不变），别人的照样合并（这是用户点名要的全量）。
        let before2 = sidecarInodes(store.items)
        store.exportXMP(.all)
        wait(store)
        let after2 = sidecarInodes(store.items)
        let own = ["p1", "p2", "p4"].map { xmp(dir, $0).path }
        check(own.allSatisfy { before2[$0] != nil && before2[$0] == after2[$0] }, "全部重写：自己的 3 个内容没变，没重写")
        check(rating(xmp(dir, "p3")) == "3", "全部重写：别人的 p3 按现在的判决合并回 3 星")
        check(store.progressText.contains("3 个本来就对"), "全部重写的提示说了几个没动", store.progressText)
        check(!store.progressText.contains("Lightroom Classic"), "全是专有 RAW：不提醒 LR 读不了", store.progressText)
    }

    // MARK: - S09-a 同名共用一个 .xmp

    private static func sharedSidecar(_ dir: URL) {
        print("== 同名不同格式的照片共用一个 .xmp")
        // s1.HEIC + s1.JPG 各自成片；C2.RAF 和 c2.dng 只差大小写（APFS 上 C2.xmp 和 c2.xmp 是同一个文件）。
        let store = makeShoot(dir, [
            Fake(id: "s1", raw: "s1.HEIC"), Fake(id: "s1_jpg", raw: "s1.JPG"), Fake(id: "t1", raw: "t1.ARW"),
            Fake(id: "C2", raw: "C2.RAF"), Fake(id: "c2_dng", raw: "c2.dng"),
        ])
        store.setOverride("s1", .reject)
        store.setOverride("s1_jpg", .pick)
        store.setOverride("t1", .usable)
        store.setOverride("C2", .pick)
        store.setOverride("c2_dng", .usable)
        store.exportXMP(.all)
        wait(store)
        let fm = FileManager.default
        check(fm.fileExists(atPath: xmp(dir, "t1").path), "不共用的 t1 照常写了")
        check(!fm.fileExists(atPath: xmp(dir, "s1").path), "s1.HEIC + s1.JPG 共用的 s1.xmp 没写")
        check(!fm.fileExists(atPath: xmp(dir, "c2").path) && !fm.fileExists(atPath: xmp(dir, "C2").path),
              "只差大小写的 C2.RAF + c2.dng 也算共用，没写")
        let warning = store.lastError ?? ""
        check(warning.contains("同名冲突 4 张") && warning.contains("s1.HEIC") && warning.contains("s1.JPG")
              && warning.contains("C2.RAF") && warning.contains("c2.dng"), "单独一条「同名冲突」、点了名", warning)
        check(store.xmpStaleCount == 4 && store.xmpSharedSidecarCount == 4,
              "跳过的不记成已同步：还算待更新 4 张、其中同名冲突 4 张", "\(store.xmpStaleCount)/\(store.xmpSharedSidecarCount)")
        store.exportXMP(.changed)
        wait(store)
        check(!fm.fileExists(atPath: xmp(dir, "s1").path) && (store.lastError ?? "").contains("同名冲突 4 张"),
              "再点「XMP 待更新」：照样不写、照样点名", store.lastError ?? "-")

        // 移废片：共用的 .xmp 只在用它的照片全都移走时才带走（由排在最后的那张、前面的移成了再带）。
        let all = store.items.map { ($0.id, $0.rawPath) }
        func photo(_ id: String) -> SidecarSharing.Photo { all.first { $0.0 == id }! }
        let alone = SidecarSharing.trashSidecars(moving: [photo("s1")], all: all)
        check(alone.carry.isEmpty && alone.kept.map(\.lastPathComponent) == ["s1.xmp"],
              "只移 s1.HEIC：s1.JPG 还在用，s1.xmp 留着")
        let both = SidecarSharing.trashSidecars(moving: [photo("s1"), photo("s1_jpg")], all: all)
        check(both.carry["s1"] == nil && both.carry["s1_jpg"]?.after == ["s1"] && both.kept.isEmpty,
              "两张都移：最后那张等前一张移成了再带走 s1.xmp")
        let single = SidecarSharing.trashSidecars(moving: [photo("t1")], all: all)
        check(single.carry["t1"]?.xmp.lastPathComponent == "t1.xmp" && single.carry["t1"]?.after == [],
              "不共用的照常带走自己的 .xmp")

        // MCP 概览（cull_session_overview）：同名冲突单独报，不当成「点重写就好」的过期。
        func overview() -> (xmp: [String: Any], warnings: [String: [String: Any]]) {
            let ov = MCPReadModel.overview(store, session: "files-selftest")
            var byCode: [String: [String: Any]] = [:]
            for w in ov["warnings"] as? [[String: Any]] ?? [] {
                if let code = w["code"] as? String { byCode[code] = w }
            }
            return (ov["xmp"] as? [String: Any] ?? [:], byCode)
        }
        let onlyShared = overview()
        let sharedWarning = onlyShared.warnings["xmp_shared_sidecar"]
        check(onlyShared.xmp["stale_count"] as? Int == 4 && onlyShared.xmp["shared_sidecar_count"] as? Int == 4
              && onlyShared.warnings["xmp_stale"] == nil
              && (sharedWarning?["message"] as? String ?? "").contains("4 张")
              && (sharedWarning?["hint"] as? String ?? "").contains("写不进去"),
              "MCP 概览：4 张全是同名冲突 → stale 4、shared_sidecar_count 4，只带 xmp_shared_sidecar、不带 xmp_stale",
              "\(onlyShared.xmp) \(onlyShared.warnings.keys.sorted())")
        store.setOverride("t1", .pick)
        let mixed = overview()
        let staleWarning = mixed.warnings["xmp_stale"]
        let hint = staleWarning?["hint"] as? String ?? ""
        check(mixed.xmp["stale_count"] as? Int == 5 && mixed.xmp["shared_sidecar_count"] as? Int == 4
              && (staleWarning?["message"] as? String ?? "").contains("有 1 张") && mixed.warnings["xmp_shared_sidecar"] != nil,
              "再改 t1：stale 5，xmp_stale 只数写得了的 1 张，同名冲突那条还在", "\(mixed.xmp) \(staleWarning ?? [:])")
        // 按钮上的字是「XMP 待更新 N 张 · 点这里重新写入」（BatchView.xmpStaleLabel），提示照抄整句，所以只核对开头
        check(hint.contains("「XMP 待更新") && !hint.contains("XMP 过期"), "xmp_stale 的提示用状态栏现在的按钮名「XMP 待更新…」", hint)
    }

    // MARK: - S09-b LR 不读 DNG / JPG 旁边的 .xmp

    private static func lightroomFormats(_ dir: URL) {
        print("== DNG / JPG 场次的 LR 提醒")
        let store = makeShoot(dir, [
            Fake(id: "d1", raw: "d1.DNG"), Fake(id: "d2", raw: "d2.dng"), Fake(id: "j1", raw: "j1.JPG"),
            Fake(id: "r1", raw: "r1.ARW"),
        ])
        store.exportXMP(.all)
        wait(store)
        let text = store.progressText
        check(text.contains("注意 3 张是 DNG/JPG") && text.contains("Lightroom Classic 不读") && text.contains("复制文件名"),
              "点名 DNG/JPG、引导复制文件名去 LR 筛", text)
        check(FileManager.default.fileExists(atPath: xmp(dir, "d1").path), "DNG 旁边照样写了 .xmp（C1 能读）")
    }
}

extension FileSafetySelfTest {
    // MARK: - S08 废片移到废纸篓避开拼图

    private static func pageIDs(_ collage: CollageStore) -> Set<String> {
        collage.isSolving ? [] : collage.project.usedPhotoIDs
    }

    fileprivate static func collageGuard(_ dir: URL) {
        print("== 废片移到废纸篓：避开拼图页、印样帧、方案")
        let ids = ["a", "b", "c", "d", "e", "f"]
        writeShoot(dir, ids.map { Fake(id: $0, raw: $0 + ".JPG", jpeg: true) })
        // 和 app 同一套接线（AppModel.make），不开实时桥。
        let model = AppModel.make(dataDir: appDataDir, pythonRoot: appConfig.resolvedPythonRoot(dataDir: appDataDir),
                                  bridge: .none)
        let batch = model.batch
        let collage = model.collage
        batch.switchSession(to: dir)
        waitUntil(0.3) { false }
        model.ensureCollageAttached()
        for id in ids { batch.setOverride(id, .reject) }
        batch.importClientPicks(["e"])
        collage.importFromBatch(ids: ["a", "b"], batch: batch, layout: true)
        check(waitUntil { pageIDs(collage) == ["a", "b"] }, "拼图排了一版 a + b", "\(pageIDs(collage).sorted())")
        var saved = false
        if case .saved = collage.saveVariant() { saved = true }
        check(saved, "存成方案")
        collage.layoutFresh(photoIDs: ["a"])
        check(waitUntil { pageIDs(collage) == ["a"] }, "现在这一版只剩 a（b 只在方案里）", "\(pageIDs(collage).sorted())")
        collage.importFromBatch(ids: ["c"], batch: batch, layout: false)
        check(waitUntil { collage.project.photos.contains { $0.id == "c" } }, "c 只进了托盘")
        // AppModel 那边攒 0.3 s 防抖再推过来（不手动刷新：验的就是这条接线）。
        check(waitUntil(10) { batch.collageInUseIDs == ["a", "b"] }, "批量页拿到拼图在用的：页上的 a、方案里的 b",
              "\(batch.collageInUseIDs.sorted())")
        check(Set(batch.trashableRejects.map(\.id)) == ["c", "d", "f"],
              "默认要移的：只在托盘的 c、没进拼图的 d f；客户选中的 e 不动", "\(batch.trashableRejects.map(\.id))")
        check(batch.trashableRejectCount == 3 && batch.collageProtectedRejectCount == 2,
              "菜单、确认框：3 张，另 2 张在拼图里", "\(batch.trashableRejectCount)/\(batch.collageProtectedRejectCount)")
        check(Set(batch.trashableRejectsIncludingCollage.map(\.id)) == ["a", "b", "c", "d", "f"],
              "「连这些一起移」：拼图里的也算上，客户选中的照样不动")

        // 印样：托盘 a b c 排成一卷，再改成一页只放 1 帧（b c 成了放不下的帧）。
        collage.makeContactSheet()
        check(waitUntil { collage.project.pages.first?.contactSheet?.frames.count == 3 }, "托盘 a b c 排成一卷印样")
        collage.updateContactSheet { sheet in
            sheet.perStrip = 1
            sheet.strips = 1
        }
        check(collage.project.usedPhotoIDs == ["a"], "一页只放 1 帧：页上只画 a", "\(collage.project.usedPhotoIDs.sorted())")
        batch.refreshCollageInUse()
        check(batch.collageInUseIDs == ["a", "b", "c"], "放不下的印样帧也算（改大容量还会画出来）",
              "\(batch.collageInUseIDs.sorted())")
        check(Set(batch.trashableRejects.map(\.id)) == ["d", "f"], "印样帧里的 c 也默认不移了")
    }
}

extension FileSafetySelfTest {
    // MARK: - S10 高 ISO RAW 复制

    fileprivate static func highISO(_ dir: URL) {
        print("== 高 ISO RAW 复制到 高ISO降噪/")
        let a = Data(repeating: 0x41, count: 3000)
        let b = Data(repeating: 0x42, count: 3200)      // 压缩 RAW：同名、大小不同
        let c = Data(repeating: 0x43, count: 3000)      // 无压缩 RAW：同名、大小一样、内容不同
        let y = Data((0..<4000).map { UInt8($0 % 251) })
        let store = makeShoot(dir, [
            Fake(id: "one/DSC_0001", raw: "one/DSC_0001.ARW", iso: 6400, content: a),
            Fake(id: "two/DSC_0001", raw: "two/DSC_0001.ARW", iso: 6400, content: b),
            Fake(id: "three/DSC_0001", raw: "three/DSC_0001.ARW", iso: 6400, content: c),
            Fake(id: "X", raw: "four/X.ARW", decode: "four/X.JPG", iso: 6400),
            Fake(id: "J", raw: "four/J.JPG", iso: 6400),
            Fake(id: "L", raw: "four/L.ARW", iso: 200),
            Fake(id: "Y", raw: "four/Y.ARW", iso: 6400, content: y),
        ])
        let fm = FileManager.default
        let dest = dir.appendingPathComponent(ImageLoader.denoiseSubfolder)
        // 旧版复制到一半断掉留下的半截（正式文件名、原片开头的 1500 字节）。
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        try? y.prefix(1500).write(to: dest.appendingPathComponent("Y.ARW"))
        func listing() -> [String] {
            ((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).sorted()
        }
        func bytes(_ name: String) -> Data? { try? Data(contentsOf: dest.appendingPathComponent(name)) }

        store.exportHighISORaws(minISO: 3200, keepersOnly: false)
        wait(store)
        let first = listing()
        let want = ["DSC_0001-2.ARW", "DSC_0001-3.ARW", "DSC_0001.ARW", "X.ARW", "Y-2.ARW", "Y.ARW"]
        check(first == want, "同名的三张都在（另存 -2、-3），只有 RAW、没有 .part", first.joined(separator: " "))
        let dsc = Set(["DSC_0001.ARW", "DSC_0001-2.ARW", "DSC_0001-3.ARW"].compactMap(bytes))
        check(dsc == [a, b, c], "三个子文件夹的 DSC_0001 内容各是各的（大小不同、大小一样都没顶掉）")
        check(bytes("Y.ARW") == y.prefix(1500) && bytes("Y-2.ARW") == y, "旧版的半截没删，完整的另存 Y-2")
        let text1 = store.progressText
        check(text1.contains("已复制 5 个 RAW") && text1.contains("另存为") && text1.contains("半截")
              && text1.contains("1 张只有 JPG"), "完成提示：5 个、点名另存和半截、JPG 没复制", text1)
        check(store.lastError == nil, "没有失败", store.lastError ?? "")
        // 「高ISO降噪/」和原片在同一块盘上（数据目录是系统盘上的临时目录）：每个副本都是克隆 —— 和以前 copyItem 一样不多占空间。
        if supportsCloning(dir) {
            let sources = store.highISOMatches(minISO: 3200, keepersOnly: false).raws.map { URL(fileURLWithPath: $0.rawPath) }
            let sourceIDs = Set(sources.compactMap(contentID))
            let copyIDs = first.filter { $0 != "Y.ARW" }.map { contentID(dest.appendingPathComponent($0)) }
            check(sourceIDs.count == 5 && copyIDs.count == 5 && Set(copyIDs.compactMap { $0 }) == sourceIDs,
                  "同一块 APFS 盘上：5 个副本都是原片的克隆（APFS 内容 id 一样，共用数据块）", "\(sourceIDs) / \(copyIDs)")
        } else {
            print("SKIP 这块盘不支持克隆，不验克隆")
        }

        store.exportHighISORaws(minISO: 3200, keepersOnly: false)
        wait(store)
        check(listing() == want, "重跑一遍：一个文件没多、没少", listing().joined(separator: " "))
        check(store.progressText.contains("已复制 0 个 RAW") && store.progressText.contains("5 个已存在跳过"),
              "重跑：5 个已存在跳过", store.progressText)
    }

    /// 这块盘能不能克隆（APFS）。
    static func supportsCloning(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true
    }

    /// APFS 给文件内容的 id：只有克隆和它的原件（都没改过）才一样。
    static func contentID(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileContentIdentifierKey]))?.fileContentIdentifier
    }

    fileprivate static func highISOSpace(_ dir: URL) {
        print("== 高 ISO RAW：克隆不了时流式复制、开工前查空间、盘满了就停")
        let fm = FileManager.default
        let store = makeShoot(dir, (1...4).map { i in
            Fake(id: "Q\(i)", raw: "Q\(i).ARW", iso: 6400, content: Data(repeating: UInt8(0x50 + i), count: 2000 + i * 100))
        })
        let dest = dir.appendingPathComponent(ImageLoader.denoiseSubfolder)
        func listing() -> [String] {
            ((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).sorted()
        }
        let sources = store.highISOMatches(minISO: 3200, keepersOnly: false).raws.map { URL(fileURLWithPath: $0.rawPath) }
        let names = sources.map(\.lastPathComponent)
        check(names.count == 4, "4 张高 ISO RAW", names.joined(separator: " "))
        guard names.count == 4 else { return }
        defer { HighISOCopier.testHooks = HighISOCopier.TestHooks() }
        func export() {
            store.exportHighISORaws(minISO: 3200, keepersOnly: false)
            wait(store)
        }

        // 克隆不了（像外接的 exFAT 盘）、只剩 1 MB：一个都不复制，连「高ISO降噪/」都不建。
        HighISOCopier.testHooks = HighISOCopier.TestHooks(noClone: true, freeBytes: 1 << 20)
        export()
        let refusal = store.lastError ?? ""
        check(refusal.contains("没复制") && refusal.contains("4 个要实打实复制") && refusal.contains("只剩")
              && !fm.fileExists(atPath: dest.path), "空间不够：不开工、不建文件夹，说要多少、剩多少", refusal)

        // 克隆不了、空间够：流式复制（.part + 大小 + SHA 校验），出来的是独立的副本。
        HighISOCopier.testHooks = HighISOCopier.TestHooks(noClone: true)
        export()
        let same = sources.allSatisfy { (try? Data(contentsOf: $0)) == (try? Data(contentsOf: dest.appendingPathComponent($0.lastPathComponent))) }
        check(store.lastError == nil && listing() == names.sorted() && same,
              "克隆不了：4 个都流式复制了、内容一样、没有 .part", "\(listing()) \(store.lastError ?? "")")
        if supportsCloning(dir) {
            check(sources.allSatisfy { contentID($0) != contentID(dest.appendingPathComponent($0.lastPathComponent)) },
                  "流式复制出来的不是克隆（走的确实是跨卷那条）")
        }

        // 盘紧的时候重跑：已经在的、一样大的不算要复制的，照常跑完、全部跳过（不被预检误拦）。
        HighISOCopier.testHooks = HighISOCopier.TestHooks(noClone: true, freeBytes: 1 << 20)
        export()
        check(store.lastError == nil && store.progressText.contains("4 个已存在跳过"),
              "只剩 1 MB 时重跑：复制好的不算进预检，4 个已存在跳过", store.lastError ?? store.progressText)

        // 复制到第 2 个盘满了：停下，后面的不再一个个写到满再删，点名没复制的。
        try? fm.removeItem(at: dest)
        HighISOCopier.testHooks = HighISOCopier.TestHooks(diskFullNames: [names[1]])
        export()
        let full = store.lastError ?? ""
        check(listing() == [names[0]], "第 2 个盘满了：只落地第 1 个，后面的没试、没有 .part", listing().joined(separator: " "))
        check(full.contains("目标盘满了") && full.contains("已复制 1 个") && full.contains("3 个没复制")
              && full.contains(names[1]) && full.contains(names[3]), "盘满的提示：已复制几个、点名没复制的 3 个", full)

        // 腾出空间再点（这次能克隆，假装只剩 1 MB）：克隆不占空间、不拦；剩下 3 个是克隆，第 1 个跳过。
        guard supportsCloning(dir) else {
            print("SKIP 这块盘不支持克隆，不验「克隆不算进预检」")
            return
        }
        HighISOCopier.testHooks = HighISOCopier.TestHooks(freeBytes: 1 << 20)
        export()
        let text = store.progressText
        check(store.lastError == nil && listing() == names.sorted() && text.contains("已复制 3 个") && text.contains("1 个已存在跳过"),
              "再点一次：剩下的 3 个复制了、第 1 个跳过；能克隆的不算进预检（只剩 1 MB 也不拦）", store.lastError ?? text)
        check(sources.dropFirst().allSatisfy { contentID($0) == contentID(dest.appendingPathComponent($0.lastPathComponent)) },
              "这 3 个是克隆")
    }
}

/// --export-xmp … --then id=判决 --incremental 的那一步：点「XMP 待更新」（只写改了的），数动了几个 sidecar。
@MainActor
enum XMPIncrementalCheck {
    static func run(_ store: BatchStore) -> Int {
        let before = FileSafetySelfTest.sidecarInodes(store.items)
        store.exportXMP(.changed)
        FileSafetySelfTest.wait(store)
        print(store.progressText)
        if let error = store.lastError { print(error) }
        let after = FileSafetySelfTest.sidecarInodes(store.items)
        let touched = after.filter { before[$0.key] != $0.value }.count
        print("只写改了的：动了 \(touched) 个 sidecar（期望 1）· XMP 过期 \(store.xmpStaleCount) 张")
        return touched
    }
}
