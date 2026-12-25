import Foundation
import CoreGraphics
import ImageIO

/// 挪了的文件夹认得回来（2026-11 全项目审查 S04 第一步）、存储卡当一场打开时不写卡（S07）：
///     LABELGUI_DATA_DIR=<临时目录> LabelGUI --session-move-selftest
/// 在数据目录里造几场假的拍摄（FileSafetySelfTest.writeShoot：小 JPEG + 手写的 manifest / layer1，不跑分析），真的改名、
/// 拷贝、删掉文件夹，逐条断言、打 PASS / FAIL：
///   - 同卷改名以后从「选择文件夹…」/ 拖进来打开新路径：沿用旧场次的 key（不开空场次），判决、客户选中都在；manifest 和
///     网格里的照片路径改到新位置；写 XMP 写在新位置；拼图托盘、方案、撤销栈里的照片路径跟上，存盘的 collage.json 也是。
///   - 拷贝出来的副本（原来的还在）不认，照常是新的一场。
///   - 从菜单点 / 重开 app：书签跟到新位置，照片路径改过去。
///   - 「重新定位文件夹…」：跨卷拷过去、原来的删了（书签解析不到）—— 指给它新位置以后 key 不变、路径改过去；
///     选错文件夹（一张这一场的照片都没有）不换书签；同名同大小、EXIF 拍摄时间不一样的（定长 RAW 的另一场）也不换。
///   - 书签解析不到（重新定位到的外接盘拔了）、原路径上又有同名不同片的文件夹：从菜单点、导卡自动打开、重开 app 都先抽查，
///     对不上不改 manifest、不换书签；照片拷回原路径的照常改过去。
///   - 导卡选日期文件夹：yyyyMMdd 被改了名 / 挪走的那一场占着（key 是原路径的哈希）就换成 yyyyMMdd-2。
///   - 实时桥（followBookmark: false）不跟书签、不认回、不改路径。
///   - 存储卡：判断表（DCIM 在卷根 + 可移除 / 可推出，或者外接的固定磁盘（CFexpress 读卡器）才算；外置 SSD 上的工作文件夹、
///     APFS / HFS+ / NTFS 的固定盘、内置盘、系统盘、网络卷不算；读不出来按「可能是」），插卡认卡（cardVolume）用同一张表，
///     真读一个系统盘上的 DCIM 文件夹不算卡；编的卷属性（CardImporter.volumeFactsOverride，不挂真的卡 —— hdiutil 挂的映像
///     会弹「可移除的宗卷」授权框）打开卡上的 DCIM/100CANON：移废片、写 XMP、高 ISO 复制、导出到卡上、选片确认表存到卡上、复制原片到卡上、水印导出到卡上（含「导出到 水印导出/」）、拼图默认目录和「选择…」选到卡上都挡住，
///     卡上一个文件都没多、没少；导出到卡外照常；外置 SSD 上的工作文件夹照常。
///   - 分析之后原图被同名覆盖保存：打开场次、导出拼图前重做预览（SourceRefresh），拼图里的尺寸跟着换，导出先问一句。
/// 只写数据目录；退出前删掉造出来的照片文件夹。
@MainActor
enum SessionMoveSelfTest {
    private static var failures = 0
    private static var passes = 0

    private static func check(_ ok: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
        if ok {
            passes += 1
            print("PASS " + what)
        } else {
            failures += 1
            let extra = detail()
            print("FAIL " + what + (extra.isEmpty ? "" : "（" + extra + "）"))
        }
    }

    static func run() -> Never {
        CollageCLI.requireIsolatedDataDir("--session-move-selftest", "会在数据目录里造假的拍摄、改名、拷贝文件夹")
        var root = appDataDir.appendingPathComponent("session-move-selftest-" + String(UUID().uuidString.prefix(8)))
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // 数据目录在 /private/tmp、/private/var 下时（LABELGUI_DATA_DIR=/private/tmp/…）：standardizedFileURL 在文件夹还在时
        // 去掉 /private、不在了就不去，BatchStore.sessionKey 跟着变 —— 改名前后按原路径算的 key 对不上。真实的拍摄文件夹不在
        // 这底下；这里换成不带 /private 的写法（同一个文件夹），算出来的 key 不随文件夹在不在变。
        if root.path.hasPrefix("/private/") {
            let alias = URL(fileURLWithPath: String(root.path.dropFirst("/private".count)), isDirectory: true)
            if SessionLocation.identity(alias.path) == SessionLocation.identity(root.path) { root = alias }
        }
        pureRebase(root.appendingPathComponent("pure"))
        relocationPure(root.appendingPathComponent("relocation-pure"))
        let model = AppModel.make(dataDir: appDataDir, pythonRoot: appConfig.resolvedPythonRoot(dataDir: appDataDir),
                                  bridge: .none)
        renamedThenPicked(root.appendingPathComponent("pick"), model: model)
        copyIsNotAdopted(root.appendingPathComponent("copy"), batch: model.batch)
        reopenFromMenu(root.appendingPathComponent("menu"), batch: model.batch)
        droppedFromRecents(root.appendingPathComponent("dropped"), batch: model.batch)
        unmatchedNotClaimed(root.appendingPathComponent("unmatched"), batch: model.batch)
        idOnlyRowsFollow(root.appendingPathComponent("idonly"), batch: model.batch)
        newFolderAtOldPath(root.appendingPathComponent("old-path"), batch: model.batch)
        dayFolderAvoidsMovedSession(root.appendingPathComponent("import-day"), batch: model.batch)
        unresolvedBookmarkAtOldPath(root.appendingPathComponent("unplugged"), batch: model.batch)
        relocate(root.appendingPathComponent("relocate"), batch: model.batch)
        relocateSameSize(root.appendingPathComponent("relocate-same-size"), batch: model.batch)
        liveBridgeDoesNotFollow(root.appendingPathComponent("live"), batch: model.batch)
        liveBridgeAfterGUIRebase(root.appendingPathComponent("live-after-gui"), batch: model.batch)
        cardTable(root.appendingPathComponent("card-table"))
        cardSession(root.appendingPathComponent("card"), model: model)
        sourceReplaced(root.appendingPathComponent("replaced"), model: model)
        try? FileManager.default.removeItem(at: root)
        print("session-move-selftest: \(passes) 通过 \(failures) 失败")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: - 分析之后原图被覆盖保存（优化分析第二轮 11）

    private static func solid(width: Int, height: Int, color: (CGFloat, CGFloat, CGFloat)) -> Data {
        let data = NSMutableData()
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return Data() }
        ctx.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    /// 图正中那个像素（画进 1×1 取）。
    private static func center(_ url: URL) -> (r: Int, g: Int, b: Int) {
        var px = [UInt8](repeating: 0, count: 4)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)?
                  .cropping(to: CGRect(x: 20, y: 20, width: 8, height: 8)),
              let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return (0, 0, 0) }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Int(px[0]), Int(px[1]), Int(px[2]))
    }

    static func sourceReplaced(_ dir: URL, model: AppModel) {
        let batch = model.batch
        let fakes = [Fake(id: "DSCF0001", raw: "DSCF0001.JPG", jpeg: true),
                     Fake(id: "DSCF0002", raw: "DSCF0002.JPG", jpeg: true)]
        FileSafetySelfTest.writeShoot(dir, fakes)
        let session = appDataDir.appendingPathComponent("sessions/" + key(dir))
        let previews = session.appendingPathComponent("previews")
        try? FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        let originals = fakes.map { dir.appendingPathComponent($0.raw) }
        // 两张红、绿的原图，预览和 layer1 的指纹都照「分析过」写好。
        for (i, url) in originals.enumerated() {
            try? solid(width: 600, height: 400, color: i == 0 ? (0.8, 0.1, 0.1) : (0.1, 0.7, 0.1)).write(to: url)
            if let loaded = ImageLoader.load(url) {
                _ = ImageLoader.savePreview(loaded.display, to: previews.appendingPathComponent("\(fakes[i].id).jpg"))
            }
        }
        let layer1URL = session.appendingPathComponent("layer1_results.json")
        if let data = try? Data(contentsOf: layer1URL),
           var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           var rows = json["results"] as? [[String: Any]] {
            for i in rows.indices {
                guard let stamp = ImageLoader.FileStamp.of(originals[i]) else { continue }
                rows[i]["src_size"] = stamp.size
                rows[i]["src_mtime"] = stamp.mtime
            }
            json["results"] = rows
            try? (try? JSONSerialization.data(withJSONObject: json))?.write(to: layer1URL)
        }
        let preview = fakes.map { previews.appendingPathComponent("\($0.id).jpg") }
        func settle() { FileSafetySelfTest.waitUntil { batch.sourceRefreshDone } }
        check(!batch.refreshesSourcesOnOpen, "命令行里打开场次默认不在后台比原图（不掺进完成摘要）")
        batch.refreshesSourcesOnOpen = true
        defer { batch.refreshesSourcesOnOpen = false }

        _ = batch.switchSession(to: dir)
        settle()
        let kept = preview.map { try? Data(contentsOf: $0) }
        check(batch.items.count == 2 && SourceRefresh.entries(in: session).isEmpty && !batch.progressText.contains("改过"),
              "原图没动：打开场次什么都不做")

        model.ensureCollageAttached()
        model.collage.importFromBatch(ids: fakes.map(\.id), batch: batch, layout: true)
        FileSafetySelfTest.waitUntil { model.collage.project.photos.count == 2 && !model.collage.project.pages.isEmpty }
        func ref(_ i: Int) -> CollagePhotoRef? { model.collage.project.photos.first { $0.id == fakes[i].id } }
        check(ref(0)?.width == 600 && ref(0)?.height == 400, "拼图里记着分析时的尺寸")

        // 第 1 张在别的软件里裁成方的、调成蓝的存回原文件；第 2 张只是修改时间变了。
        try? solid(width: 400, height: 400, color: (0.1, 0.2, 0.9)).write(to: originals[0])
        let later = Date().addingTimeInterval(120)
        try? FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: originals[1].path)
        _ = batch.switchSession(to: dir)
        settle()
        let now = center(preview[0])
        check(now.b > 180 && now.r < 80, "覆盖保存过的那张：打开场次时预览按现在的文件重做了", "\(now)")
        check((try? Data(contentsOf: preview[1])) == kept[1], "只是修改时间变了、画面没变的：预览一个字节不变")
        check(batch.progressText.hasPrefix("1 张照片分析之后改过"), "状态栏说改过几张（只改了时间的不算）", batch.progressText)
        check(ref(0)?.width == 400 && ref(0)?.height == 400, "拼图里的尺寸跟着换", "\(ref(0)?.width ?? 0)×\(ref(0)?.height ?? 0)")
        check(batch.items.count == 2 && batch.items.allSatisfy { $0.sharpness == 90 }, "判决、指标照原来的")

        // 开着的时候又改了一张：按导出时先重做、问一次。
        try? solid(width: 600, height: 400, color: (0.9, 0.8, 0.1)).write(to: originals[1])
        let out = dir.appendingPathComponent("拼图导出")
        model.collage.exportOptions.outputPath = out.path
        model.collage.export()
        let warned = center(preview[1])
        check(model.collage.exportConfirm?.contains("分析之后改过") == true && !model.collage.isExporting,
              "导出前发现原图改过：先问一句，不直接导", model.collage.exportConfirm ?? "没问")
        check(warned.r > 180 && warned.g > 150 && warned.b < 90, "导出前预览已经换成现在的样子", "\(warned)")
        model.collage.exportConfirm = nil
        model.collage.export()
        check(model.collage.exportConfirm?.contains("分析之后改过") != true, "问过一次、没有再改：不重复问",
              model.collage.exportConfirm ?? "")
        model.collage.exportConfirm = nil
        FileSafetySelfTest.waitUntil { !model.collage.isExporting }

        // 同名换成了别的照片（拍摄时间和分析时记的不一样）：不是修图存回，预览留着分析时那张。
        let before = try? Data(contentsOf: preview[0])
        FileSafetySelfTest.datedJPEG(originals[0], time: "2026:05:01 09:00:00", width: 120)
        _ = batch.switchSession(to: dir)
        settle()
        check((try? Data(contentsOf: preview[0])) == before, "同名换了别的照片：预览不换成新照片")
        check(batch.progressText.contains("换成了别的照片") && !batch.progressText.contains("张照片分析之后改过"),
              "状态栏说的是换了照片、要重新分析", batch.progressText)
        model.collage.export()
        check(model.collage.exportConfirm?.contains("换成了别的照片") == true
                && model.collage.exportConfirm?.contains("画布已经换成") != true,
              "导出前照样问一句，不说画布换过了", model.collage.exportConfirm ?? "没问")
        model.collage.exportConfirm = nil
    }

    // MARK: - 小工具

    typealias Fake = FileSafetySelfTest.Fake

    private static func shoot(_ dir: URL) -> [Fake] {
        [Fake(id: "DSCF0001", raw: "DSCF0001.JPG", jpeg: true),
         Fake(id: "DSCF0002", raw: "DSCF0002.JPG", jpeg: true),
         Fake(id: "IMG_0003", raw: "第二机位/IMG_0003.JPG", jpeg: true)]
    }

    private static func manifestPhotoDir(_ key: String) -> String? {
        let url = appDataDir.appendingPathComponent("sessions/\(key)/manifest.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["photo_dir"] as? String
    }

    private static func key(_ dir: URL) -> String { BatchStore.sessionKey(for: dir) }

    /// 在 `dir` 下面（书签解析出来的是真实路径 /private/tmp/…，照写法和真实路径两种都认）。
    private static func under(_ path: String, _ dir: URL) -> Bool {
        if path.hasPrefix(dir.path + "/") { return true }
        // resolvingSymlinksInPath 会把 /private 又去掉，用 realpath。
        guard let real = realpath(dir.path, nil) else { return false }
        defer { free(real) }
        return path.hasPrefix(String(cString: real) + "/")
    }

    /// 这一场 manifest 的 photo_dir 就是 `dir`（按设备号 + inode 比）。
    private static func manifestAt(_ key: String, _ dir: URL) -> Bool {
        sameDir(manifestPhotoDir(key).map { URL(fileURLWithPath: $0) }, dir)
    }

    private static func pathsUnder(_ batch: BatchStore, _ dir: URL) -> Bool {
        !batch.items.isEmpty && batch.items.allSatisfy {
            under($0.rawPath, dir) && under($0.decodePath, dir) && FileManager.default.fileExists(atPath: $0.rawPath)
        }
    }

    private static func entry(_ batch: BatchStore, _ key: String) -> BatchStore.SessionEntry? {
        batch.recentSessions.first { $0.key == key }
    }

    private static func sameDir(_ a: URL?, _ b: URL) -> Bool {
        guard let a, let x = SessionLocation.identity(a.path) else { return false }
        return x == SessionLocation.identity(b.path)
    }

    /// 批量页来的照片（有 previewPath）：托盘、方案里各张的路径。
    private static func collagePaths(_ p: CollageProject) -> [String] {
        let tray = p.photos.filter { $0.previewPath != nil }.map(\.path)
        let saved = p.variants.flatMap { $0.project.photos.filter { $0.previewPath != nil }.map(\.path) }
        return tray + saved
    }

    // MARK: - 纯函数

    private static func pureRebase(_ dir: URL) {
        print("== 路径换根（纯函数）")
        check(SessionLocation.rebased("/a/b/c.jpg", from: "/a/b", to: "/x") == "/x/c.jpg", "旧根下面的换到新根下")
        check(SessionLocation.rebased("/a/b/sub/c.jpg", from: "/a/b/", to: "/x/") == "/x/sub/c.jpg", "结尾带 / 的根也认")
        check(SessionLocation.rebased("/a/bc/c.jpg", from: "/a/b", to: "/x") == nil, "按整段比：/a/bc 不在 /a/b 下面")
        check(SessionLocation.rebased("/a/b", from: "/a/b", to: "/x") == nil, "根本身不是照片，不换")
        // 同一个文件夹换了写法（/private/var 和 /var）：不改 manifest。
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let session = dir.appendingPathComponent("session")
        try? fm.createDirectory(at: session, withIntermediateDirectories: true)
        let real = dir.resolvingSymlinksInPath().path
        let alias = real.hasPrefix("/private/") ? String(real.dropFirst("/private".count)) : "/private" + real
        if SessionLocation.identity(alias) == SessionLocation.identity(real) {
            let json: [String: Any] = ["photo_dir": alias, "photos": [["id": "x", "raw_path": alias + "/x.jpg"]]]
            try? JSONSerialization.data(withJSONObject: json).write(to: session.appendingPathComponent("manifest.json"))
            let before = manifestText(session)
            let result = SessionLocation.rebaseManifest(in: session, to: URL(fileURLWithPath: real))
            check(result.rebase == nil && !result.failed && manifestText(session) == before,
                  "同一个文件夹换了写法（\(alias.hasPrefix("/private") ? "/private 前缀" : "去掉 /private")）：manifest 不动")
        }
        // 真挪了：photo_dir、raw_path、decode_path 改过去，preview_path、别的字段不动，不在旧根下的不动。
        let old = dir.appendingPathComponent("旧").path
        let new = dir.appendingPathComponent("新")
        try? fm.createDirectory(at: new, withIntermediateDirectories: true)
        let photos: [[String: Any]] = [
            ["id": "a", "raw_path": old + "/a.RAF", "decode_path": old + "/a.JPG", "preview_path": "previews/a.jpg", "camera": "X-T5"],
            ["id": "b", "raw_path": "/别处/b.JPG", "decode_path": "/别处/b.JPG", "preview_path": "previews/b.jpg"],
        ]
        let json: [String: Any] = ["photo_dir": old, "photos": photos]
        try? JSONSerialization.data(withJSONObject: json).write(to: session.appendingPathComponent("manifest.json"))
        let moved = SessionLocation.rebaseManifest(in: session, to: new)
        let after = (try? Data(contentsOf: session.appendingPathComponent("manifest.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let rows = after?["photos"] as? [[String: Any]] ?? []
        let a = rows.first { $0["id"] as? String == "a" } ?? [:]
        let b = rows.first { $0["id"] as? String == "b" } ?? [:]
        check(moved.rebase == SessionLocation.ManifestRebase(from: old, rows: 1, unmatched: 1)
              && after?["photo_dir"] as? String == new.path,
              "挪了：photo_dir 改成新位置，改了 1 行（不在旧根下的那 1 行记成没换过去）", "\(String(describing: moved.rebase))")
        check(a["raw_path"] as? String == new.path + "/a.RAF" && a["decode_path"] as? String == new.path + "/a.JPG"
              && a["preview_path"] as? String == "previews/a.jpg" && a["camera"] as? String == "X-T5",
              "raw_path / decode_path 换根，preview_path 和别的字段不动", "\(a)")
        check(b["raw_path"] as? String == "/别处/b.JPG", "不在旧根下面的路径不动")
        let missing = SessionLocation.rebaseManifest(in: session, to: dir.appendingPathComponent("不存在"))
        check(missing.rebase == nil && !missing.failed, "新位置不存在：不改")
        spelledDifferently(dir)
    }

    /// 枚举器给的照片路径是真实路径，photo_dir 是调用方给的写法（/var 和 /private/var、拍摄文件夹在符号链接底下）：
    /// 改名以后照样按相对位置换过去；一行都换不过去的整份不写、photo_dir 不改（下次打开再试）。
    private static func spelledDifferently(_ dir: URL) {
        let fm = FileManager.default
        let session = dir.appendingPathComponent("session-spelling")
        try? fm.createDirectory(at: session, withIntermediateDirectories: true)
        func write(photoDir: String, raw: String) {
            let json: [String: Any] = ["photo_dir": photoDir, "photos": [["id": "a", "raw_path": raw, "decode_path": raw]]]
            try? JSONSerialization.data(withJSONObject: json).write(to: session.appendingPathComponent("manifest.json"))
        }
        func rows() -> [String: Any] {
            let json = (try? Data(contentsOf: session.appendingPathComponent("manifest.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            return (json?["photos"] as? [[String: Any]])?.first ?? [:]
        }
        guard let realC = realpath(dir.path, nil) else {
            check(false, "取测试目录的真实路径")
            return
        }
        let real = String(cString: realC)
        free(realC)

        // (a) photo_dir 是 /var/…（或者 /private/var/…），照片路径是另一种写法。
        let plainOld = dir.appendingPathComponent("写法旧")
        let plainNew = dir.appendingPathComponent("写法新")
        try? fm.createDirectory(at: plainOld, withIntermediateDirectories: true)
        let realOld = real + "/写法旧"
        let alias = realOld.hasPrefix("/private/") ? String(realOld.dropFirst("/private".count)) : "/private" + realOld
        if SessionLocation.identity(alias) == SessionLocation.identity(realOld) {
            write(photoDir: alias, raw: realOld + "/a.JPG")
            try? fm.moveItem(at: plainOld, to: plainNew)
            let r = SessionLocation.rebaseManifest(in: session, to: plainNew)
            let row = rows()
            check(r.rebase?.rows == 1 && r.rebase?.unmatched == 0
                  && row["raw_path"] as? String == plainNew.path + "/a.JPG" && row["decode_path"] as? String == plainNew.path + "/a.JPG",
                  "photo_dir 和照片路径一个带 /private、一个不带：改名以后照片路径照样换过去", "\(String(describing: r.rebase)) \(row)")
        }

        // (b) 拍摄文件夹在符号链接底下：photo_dir 是链接的写法，照片路径是真实路径；改名以后链接那一级还在，旧根已经不在了。
        let parent = dir.appendingPathComponent("真实上级")
        let link = dir.appendingPathComponent("链接上级")
        try? fm.createDirectory(at: parent.appendingPathComponent("拍摄"), withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: link, withDestinationURL: parent)
        write(photoDir: link.path + "/拍摄", raw: real + "/真实上级/拍摄/a.JPG")
        try? fm.moveItem(at: parent.appendingPathComponent("拍摄"), to: parent.appendingPathComponent("拍摄改名"))
        let target = URL(fileURLWithPath: real + "/真实上级/拍摄改名")
        let viaLink = SessionLocation.rebaseManifest(in: session, to: target)
        let linkRow = rows()
        check(viaLink.rebase?.rows == 1 && linkRow["raw_path"] as? String == target.path + "/a.JPG",
              "拍摄文件夹在符号链接底下、改了名：照片路径按相对位置换过去（不再只改 photo_dir）",
              "\(String(describing: viaLink.rebase)) \(linkRow)")

        // (c) 照片路径怎么都对不上 photo_dir：整份不写，photo_dir 不改，不说改好了。
        let elsewhere = dir.appendingPathComponent("对不上的新位置")
        try? fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        write(photoDir: dir.appendingPathComponent("对不上的旧位置").path, raw: "/完全别处/x.JPG")
        let before = manifestText(session)
        let none = SessionLocation.rebaseManifest(in: session, to: elsewhere)
        check(none.rebase?.untouched == true && none.rebase?.unmatched == 1 && !none.failed && manifestText(session) == before,
              "照片路径一条都对不上：manifest 原样（photo_dir 也没改，下次打开再试）", "\(String(describing: none.rebase))")
    }

    private static func manifestText(_ session: URL) -> String {
        (try? String(contentsOf: session.appendingPathComponent("manifest.json"), encoding: .utf8)) ?? ""
    }

    // MARK: - 改名以后从「选择文件夹…」打开

    private static func renamedThenPicked(_ root: URL, model: AppModel) {
        print("== 同卷改名以后从「选择文件夹…」/ 拖进来打开新路径")
        let fm = FileManager.default
        let batch = model.batch
        let collage = model.collage
        let a = root.appendingPathComponent("婚礼 0321")
        let b = root.appendingPathComponent("婚礼 0321 已交付")
        FileSafetySelfTest.writeShoot(a, shoot(a))
        check(batch.switchSession(to: a) && batch.items.count == 3, "打开原来的文件夹：3 张", "\(batch.items.count)")
        FileSafetySelfTest.waitUntil(0.3) { false }
        model.ensureCollageAttached()
        batch.setOverride("DSCF0002", .reject)
        batch.importClientPicks(["DSCF0001"])
        collage.importFromBatch(ids: ["DSCF0001", "DSCF0002"], batch: batch, layout: true)
        let laidOut = FileSafetySelfTest.waitUntil {
            !collage.isSolving && collage.project.usedPhotoIDs == ["DSCF0001", "DSCF0002"]
        }
        check(laidOut, "拼图排了一版", "\(collage.project.usedPhotoIDs.sorted())")
        var saved = false
        if case .saved = collage.saveVariant() { saved = true }
        check(saved, "存成方案")
        collage.importFromBatch(ids: ["IMG_0003"], batch: batch, layout: false)
        check(FileSafetySelfTest.waitUntil { collage.project.photos.count == 3 } && collage.canUndo,
              "IMG_0003 进了托盘（撤销栈里有东西）")
        let keyA = key(a)
        check(batch.sessionDir.lastPathComponent == keyA, "场次 key 是按原来的路径算的")

        do {
            try fm.moveItem(at: a, to: b)
        } catch {
            check(false, "改名", error.localizedDescription)
            return
        }
        check(batch.switchSession(to: b), "打开改了名的文件夹")
        check(batch.sessionDir.lastPathComponent == keyA, "沿用原来那一场的 key（不开新的空场次）",
              batch.sessionDir.lastPathComponent)
        check(!fm.fileExists(atPath: appDataDir.appendingPathComponent("sessions/\(key(b))").path),
              "没按新路径建场次目录")
        check(batch.items.count == 3 && batch.overrides["DSCF0002"] == .reject && batch.clientPicks.contains("DSCF0001"),
              "3 张、人工改判、客户选中都在", "\(batch.items.count) \(batch.overrides) \(batch.clientPicks)")
        check(sameDir(batch.photoDir, b) && pathsUnder(batch, b), "网格里的照片路径都在新位置",
              batch.items.map(\.rawPath).joined(separator: ", "))
        check(manifestPhotoDir(keyA) == b.path, "manifest 的 photo_dir 改成新位置", manifestPhotoDir(keyA) ?? "nil")
        check(batch.progressText.contains("认出了"), "状态栏说认出了哪一场", batch.progressText)
        let row = entry(batch, keyA)
        check(row?.path == a.path && row?.name == b.lastPathComponent && entry(batch, key(b)) == nil,
              "最近场次：还是原来那一条（path 钉着原路径，名字换成新的），没多出一条", "\(String(describing: row))")

        // 拼图：AppModel 的订阅下一拍才挂；托盘、方案、撤销栈里的路径都跟上。
        model.ensureCollageAttached()
        let followed = FileSafetySelfTest.waitUntil(10) {
            let paths = collagePaths(collage.project)
            return paths.count >= 5 && paths.allSatisfy { under($0, b) }
        }
        check(followed, "拼图托盘和方案里的照片路径跟到新位置", collagePaths(collage.project).joined(separator: ", "))
        collage.undo()
        let undone = collagePaths(collage.project)
        check(!undone.isEmpty && undone.allSatisfy { under($0, b) }, "撤销一步回去的那一版也是新位置",
              undone.joined(separator: ", "))
        collage.redo()
        // 落盘（换到别的场次会先把这一场的存下来），读回来看 collage.json。
        collage.attach(sessionDir: nil, photoDir: nil, batch: nil)
        let file = appDataDir.appendingPathComponent("sessions/\(keyA)/collage.json")
        if case .ok(let disk) = SessionFiles.read(CollageProject.self, at: file, moveAside: false) {
            let paths = collagePaths(disk)
            check(paths.count >= 5 && paths.allSatisfy { under($0, b) }, "存盘的 collage.json 里也是新位置",
                  paths.joined(separator: ", "))
        } else {
            check(false, "读回 collage.json")
        }
        model.ensureCollageAttached()

        // 写 XMP：写在新位置的照片旁边。
        batch.exportXMP(.all)
        FileSafetySelfTest.wait(batch)
        let sidecars = ["DSCF0001", "DSCF0002", "第二机位/IMG_0003"].map { b.appendingPathComponent($0 + ".xmp").path }
        check(sidecars.allSatisfy(fm.fileExists(atPath:)) && !fm.fileExists(atPath: a.path),
              "写 XMP：3 个 .xmp 都写在新位置，原来的位置没被建回来", batch.lastError ?? "")
    }

    /// 认回以后这一条登记的是原路径、书签指着新位置；原路径上又有了新文件夹（同一天第二次导卡）：照旧打开原来那一场，
    /// 但说清楚新文件夹没打开、要改名再开。
    private static func newFolderAtOldPath(_ root: URL, batch: BatchStore) {
        print("== 原路径上又有了新文件夹：打开的是挪走的那一场，说清楚")
        let fm = FileManager.default
        let p = root.appendingPathComponent("20261104")
        let q = root.appendingPathComponent("20261104 张三")
        FileSafetySelfTest.writeShoot(p, shoot(p))
        check(batch.switchSession(to: p) && batch.items.count == 3, "打开导卡建的文件夹")
        try? fm.moveItem(at: p, to: q)
        check(batch.switchSession(to: q) && batch.sessionDir.lastPathComponent == key(p), "改名以后从「选择文件夹…」打开：认回")
        check(batch.switchSession(to: p) && !(batch.lastError ?? "").contains("另一个文件夹"),
              "原路径上没有东西时从菜单点：照常跟书签，不说「另一个文件夹」", batch.lastError ?? "")
        check(batch.lastSwitchOpenedElsewhere == nil, "　…… 也不交出「打开的是别处那一场」（调用方照常分析、照常问）")
        // 第二张卡导到同一个日期文件夹。
        try? fm.createDirectory(at: p, withIntermediateDirectories: true)
        try? Data(repeating: 0x45, count: 800).write(to: p.appendingPathComponent("DSCF9001.JPG"))
        check(batch.switchSession(to: p), "打开原路径上的新文件夹")
        let error = batch.lastError ?? ""
        check(sameDir(batch.photoDir, q) && error.contains("另一个文件夹") && error.contains("20261104 张三") && error.contains("改个名"),
              "打开的是挪走的那一场，红条说原路径现在是另一个文件夹、要改名再开", error)
        check(manifestAt(key(p), q), "原来那一场的 manifest 没被改到新文件夹上")
        check(sameDir(batch.lastSwitchOpenedElsewhere, q), "switchSession 交出打开的是挪到别处的那一场（调用方别接着分析、别问「已有分析结果」）")
        // 导卡自动打开（openFinishedImport：「这次导进一个已有的文件夹…」选了原路径）也走这条：不接着分析（分析的会是挪走的
        // 那一场、红条被清掉），导入横幅说怎么打开新导的这批。
        batch.importNotice = nil
        batch.finishedImport = CardImporter.FinishedImport(folder: p, analyze: true, shots: 1)
        batch.openFinishedImport()
        let analyzing = batch.isRunning
        FileSafetySelfTest.wait(batch)
        let afterImport = batch.lastError ?? ""
        let notice = batch.importNotice ?? ""
        check(!analyzing && afterImport.contains("另一个文件夹") && sameDir(batch.photoDir, q),
              "导卡自动打开：没接着分析挪走的那一场，红条还在", afterImport)
        check(notice.contains("1 张导到了") && notice.contains("改个名") && notice.contains("选择文件夹") && batch.finishedImport == nil,
              "导入横幅说新导的这批没打开、要先改名再用「选择文件夹…」打开（横幅不留着等再点）", notice)
        check(!batch.items.contains { under($0.rawPath, p) } && manifestAt(key(p), q),
              "新导的照片没混进挪走的那一场，manifest 还指着挪走的位置")
        batch.importNotice = nil
    }

    /// 书签解析不到（重新定位到的外接盘拔了）、原路径上又有了一个文件夹（同一天又导了一张卡、同名不同片）：以前 rebaseManifest
    /// 不核对就把 manifest 改回原路径，移废片、写 XMP 就作用到新卡里同名的照片上，书签也被换成原路径（盘插回去也认不回来）。
    /// 现在先抽查：对不上的 manifest、书签都不动，照片文件夹按记的位置算；原路径上真是这一场的照片（拷回来了）照常改过去。
    private static func unresolvedBookmarkAtOldPath(_ root: URL, batch: BatchStore) {
        print("== 书签解析不到、原路径上又有文件夹：先核对，对不上不改回原路径")
        let fm = FileManager.default
        let p = root.appendingPathComponent("20261104")
        let r = root.appendingPathComponent("T7 上的婚礼A")
        let unplugged = root.appendingPathComponent("拔下来的 T7 上的")
        FileSafetySelfTest.writeShoot(p, shoot(p))
        stampLayer1(p)
        check(batch.switchSession(to: p) && batch.items.count == 3, "打开原来的文件夹")
        batch.setOverride("DSCF0002", .reject)
        try? fm.copyItem(at: p, to: r)
        try? fm.removeItem(at: p)
        guard let row = entry(batch, key(p)) else {
            check(false, "最近场次里有这一场")
            return
        }
        check(batch.relocateSession(row, to: r) && manifestAt(key(p), r), "重新定位到外接盘上：manifest 改到那里", batch.lastError ?? "")
        // 盘拔了：那个位置不在了（删掉之前拷一份当盘上的东西；改名不行 —— 书签跟着改名走），书签解析不到。
        try? fm.copyItem(at: r, to: unplugged)
        try? fm.removeItem(at: r)
        let bookmark = entry(batch, key(p))?.bookmark
        check(bookmark != nil && bookmark.flatMap(SessionLocation.resolveQuietly) == nil, "盘拔了：书签解析不到")
        let recordedDir = manifestPhotoDir(key(p))
        // 同一天又导了一张卡：原路径上建出一个新文件夹，同名、大小不一样（相机计数器转了一圈 / 第二机位）。
        for (i, rel) in ["DSCF0001.JPG", "DSCF0002.JPG", "第二机位/IMG_0003.JPG"].enumerated() {
            let url = p.appendingPathComponent(rel)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(repeating: 0x46, count: 1500 + i).write(to: url)
        }
        func refusedHere(_ store: BatchStore, _ how: String) {
            let error = store.lastError ?? ""
            check(manifestPhotoDir(key(p)) == recordedDir, "\(how)：manifest 还指着外接盘上的位置，没被改回原路径",
                  manifestPhotoDir(key(p)) ?? "nil")
            check(!store.progressText.contains("已改到"), "\(how)：状态栏不说「照片路径已改到现在的位置」", store.progressText)
            check(error.contains("不是这一场的照片") && error.contains("只有 0 张") && error.contains("重新定位文件夹"),
                  "\(how)：红条说原路径上的不是这一场的照片、路径没改、怎么办", error)
            let outside = !store.items.contains { under($0.rawPath, p) || under($0.decodePath, p) }
            check(!sameDir(store.photoDir, p) && store.items.count == 3 && outside,
                  "\(how)：照片文件夹不算原路径上那个，网格里的照片路径一张都不在那里",
                  store.items.map(\.rawPath).joined(separator: ", "))
            check(entry(store, key(p))?.bookmark == bookmark, "\(how)：书签没被换成原路径上的新文件夹（盘插回去还认得出）")
        }
        batch.progressText = ""
        check(batch.switchSession(to: URL(fileURLWithPath: row.path)), "从菜单点这一场（传的是原路径）")
        refusedHere(batch, "从菜单点")
        check(batch.overrides["DSCF0002"] == .reject, "　…… 人工改判还在")
        check(batch.lastSwitchOpenedElsewhere?.path == recordedDir, "　…… switchSession 交出打开的是记在别处的那一场")
        // 导卡自动打开（「这次导进一个已有的文件夹…」选了原路径）：同样不改，也不接着分析。
        batch.importNotice = nil
        batch.progressText = ""
        batch.finishedImport = CardImporter.FinishedImport(folder: p, analyze: true, shots: 3)
        batch.openFinishedImport()
        let analyzing = batch.isRunning
        FileSafetySelfTest.wait(batch)
        refusedHere(batch, "导卡自动打开")
        check(!analyzing && (batch.importNotice ?? "").contains("改个名"), "　…… 没接着分析，横幅说要先改名",
              batch.importNotice ?? "")
        batch.importNotice = nil
        // 重开 app（这一场是最近一条）：启动时重开它也不改。
        let relaunched = BatchStore(dataDir: appDataDir, pythonRoot: appConfig.resolvedPythonRoot(dataDir: appDataDir))
        check(relaunched.sessionDir.lastPathComponent == key(p), "重开 app：重开的是这一场")
        refusedHere(relaunched, "重开 app")
        // 原路径上真是这一场的照片（从盘上拷回来了）：抽查对得上，照常改过去。
        try? fm.removeItem(at: p)
        try? fm.copyItem(at: unplugged, to: p)
        batch.progressText = ""
        check(batch.switchSession(to: URL(fileURLWithPath: row.path)) && manifestAt(key(p), p) && pathsUnder(batch, p),
              "照片拷回了原路径：抽查对得上，manifest 和照片路径改回原路径", manifestPhotoDir(key(p)) ?? "nil")
        check(batch.progressText.contains("已改到") && !(batch.lastError ?? "").contains("不是这一场"),
              "　…… 状态栏说改好了，不报「不是这一场的照片」", "\(batch.progressText) / \(batch.lastError ?? "")")
        check(batch.overrides["DSCF0002"] == .reject, "　…… 人工改判还在")
    }

    /// 导卡选日期文件夹（CardImporter.target → dayFolder）：yyyyMMdd 这个名字被改了名 / 挪走的那一场占着（key 是原路径的
    /// 哈希）就换成 yyyyMMdd-2，新卡导进一个干净的新场次；同一天接着导、文件夹还是那一场的照旧导进去。
    private static func dayFolderAvoidsMovedSession(_ root: URL, batch: BatchStore) {
        print("== 导卡选日期文件夹：名字被挪走的那一场占着就换成 -2")
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let now = Date()
        let day = CardImporter.dayFormatter.string(from: now)
        var settings = CardImporter.DestinationSettings()
        settings.root = CardImporter.savedFolder(for: root)
        func destination(_ choice: CardImporter.DestinationChoice = .saved) -> CardImporter.Target {
            CardImporter.target(settings: settings, choice: choice, now: now, dataDir: appDataDir)
        }
        func named(_ target: CardImporter.Target, _ name: String) -> Bool {
            target.destination.lastPathComponent == name && sameDir(target.destination.deletingLastPathComponent(), root)
        }
        let p = root.appendingPathComponent(day)
        let q = root.appendingPathComponent(day + " 张三")
        let p2 = root.appendingPathComponent(day + "-2")
        let first = destination()
        check(named(first, day) && first.issue == nil, "还没有场次：导进 \(day)", first.destination.path)
        FileSafetySelfTest.writeShoot(p, shoot(p))
        check(batch.switchSession(to: p) && batch.items.count == 3, "第一张卡导进 \(day)、分析过")
        check(named(destination(), day), "同一天再导、文件夹还是那一场的：照旧导进 \(day)（追加）", destination().destination.path)
        try? fm.moveItem(at: p, to: q)
        check(named(destination(), day + "-2"), "那一场改了名、还没重新打开过（manifest 还记着原路径，原路径不在了）：换成 \(day)-2",
              destination().destination.path)
        check(batch.switchSession(to: q) && batch.sessionDir.lastPathComponent == key(p) && manifestAt(key(p), q),
              "从改了名的文件夹打开：认回，manifest 改到新名字")
        check(named(destination(), day + "-2"), "manifest 记的照片文件夹在别处：换成 \(day)-2", destination().destination.path)
        try? fm.createDirectory(at: p, withIntermediateDirectories: true)
        check(named(destination(), day + "-2"), "原路径上又有了一个文件夹（不是那一场的）：照样换成 \(day)-2",
              destination().destination.path)
        let existing = destination(.existing(p))
        check(existing.destination.lastPathComponent == day && existing.appending,
              "「这次导进一个已有的文件夹…」选的就是原路径：不改名（用户自己选的）", existing.destination.path)
        FileSafetySelfTest.writeShoot(p2, [Fake(id: "DSCF7001", raw: "DSCF7001.JPG", jpeg: true)])
        check(batch.switchSession(to: p2) && batch.items.count == 1, "第二张卡导进 \(day)-2、分析过")
        check(named(destination(), day + "-2"), "同一天第三张卡：\(day)-2 是它自己那一场的，照旧导进去（追加）",
              destination().destination.path)
        try? fm.moveItem(at: p2, to: root.appendingPathComponent(day + "-2 李四"))
        check(named(destination(), day + "-3"), "\(day)-2 也被挪走的那一场占着：换成 \(day)-3", destination().destination.path)
        check(!CardImporter.nameTakenByMovedSession(root.appendingPathComponent("从没分析过"),
                                                    sessionsDir: appDataDir.appendingPathComponent("sessions")),
              "从没分析过的名字（没有 manifest）：不算占着")
    }

    // MARK: - 拷贝出来的副本

    private static func copyIsNotAdopted(_ root: URL, batch: BatchStore) {
        print("== 拷贝出来的副本（原来的还在）不认")
        let fm = FileManager.default
        let c = root.appendingPathComponent("原件")
        let d = root.appendingPathComponent("副本")
        FileSafetySelfTest.writeShoot(c, shoot(c))
        check(batch.switchSession(to: c) && batch.items.count == 3, "打开原件")
        try? fm.copyItem(at: c, to: d)
        check(batch.switchSession(to: d), "打开副本")
        check(batch.sessionDir.lastPathComponent == key(d) && batch.items.isEmpty,
              "副本是新的一场（空的，等分析）", "\(batch.sessionDir.lastPathComponent) \(batch.items.count)")
        check(manifestPhotoDir(key(c)) == c.path, "原件那一场的 manifest 没动")
        let resolved = entry(batch, key(c))?.bookmark.flatMap(SessionLocation.resolveQuietly)
        check(sameDir(resolved, c), "原件那一条的书签还指着原件")
    }

    // MARK: - 从菜单点 / 重开 app

    private static func reopenFromMenu(_ root: URL, batch: BatchStore) {
        print("== 从菜单点 / 重开 app：书签跟到新位置，照片路径改过去")
        let fm = FileManager.default
        let e = root.appendingPathComponent("菜单原名")
        let f = root.appendingPathComponent("菜单新名")
        FileSafetySelfTest.writeShoot(e, shoot(e))
        check(batch.switchSession(to: e) && batch.items.count == 3, "打开原来的文件夹")
        try? fm.moveItem(at: e, to: f)
        guard let row = entry(batch, key(e)) else {
            check(false, "最近场次里有这一场")
            return
        }
        check(batch.switchSession(to: URL(fileURLWithPath: row.path)), "从菜单点原来那一条（传的是原路径）")
        check(batch.sessionDir.lastPathComponent == key(e) && sameDir(batch.photoDir, f) && pathsUnder(batch, f),
              "key 不变，照片路径改到新位置", batch.items.map(\.rawPath).joined(separator: ", "))
        check(manifestAt(key(e), f) && batch.progressText.contains("挪过"), "manifest 改了、状态栏说了一声",
              batch.progressText)
        // 重开 app（这一场是最近一条）：启动时重开它，路径已经是新的。
        let relaunched = BatchStore(dataDir: appDataDir, pythonRoot: appConfig.resolvedPythonRoot(dataDir: appDataDir))
        check(relaunched.sessionDir.lastPathComponent == key(e) && pathsUnder(relaunched, f),
              "重开 app：还是这一场，照片路径在新位置")
    }

    /// 掉出「最近 15 场」以后改名 / 挪走：靠另存的全量书签找回来（最近场次里已经没有它了）。
    private static func droppedFromRecents(_ root: URL, batch: BatchStore) {
        print("== 掉出最近 15 场以后改名：照样找回")
        let fm = FileManager.default
        let old = root.appendingPathComponent("婚礼原名")
        let new = root.appendingPathComponent("婚礼已交付")
        let gone = root.appendingPathComponent("移除过")
        let reused = root.appendingPathComponent("固定工作文件夹")
        FileSafetySelfTest.writeShoot(old, shoot(old))
        FileSafetySelfTest.writeShoot(gone, shoot(gone))
        FileSafetySelfTest.writeShoot(reused, shoot(reused))
        // 固定工作文件夹那一场记上分析时的大小（下面整批换掉内容，要核对得出来）。
        let layer1URL = appDataDir.appendingPathComponent("sessions/\(key(reused))/layer1_results.json")
        if var json = (try? Data(contentsOf: layer1URL))
            .flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
           var rows = json["results"] as? [[String: Any]] {
            for i in rows.indices {
                let rel = shoot(reused).first { $0.id == rows[i]["id"] as? String }?.raw ?? ""
                rows[i]["src_size"] = ImageLoader.FileStamp.of(reused.appendingPathComponent(rel))?.size
            }
            json["results"] = rows
            try? JSONSerialization.data(withJSONObject: json).write(to: layer1URL)
        }
        check(batch.switchSession(to: old) && batch.items.count == 3, "打开第一场")
        batch.setOverride("DSCF0001", .pick)
        check(batch.switchSession(to: gone), "打开第二场")
        batch.setOverride("DSCF0002", .pick)
        if let row = entry(batch, key(gone)) { batch.removeSession(row) }
        check(batch.switchSession(to: reused), "打开固定工作文件夹")
        batch.setOverride("DSCF0001", .reject)
        for i in 0..<16 {
            let other = root.appendingPathComponent("别的场次\(i)")
            FileSafetySelfTest.writeShoot(other, [Fake(id: "X\(i)", raw: "X\(i).JPG", jpeg: true)])
            _ = batch.switchSession(to: other)
        }
        check(entry(batch, key(old)) == nil && entry(batch, key(reused)) == nil, "第 16 场以后它们掉出了菜单")

        try? fm.moveItem(at: old, to: new)
        check(batch.switchSession(to: new), "打开改了名的文件夹")
        check(batch.sessionDir.lastPathComponent == key(old) && batch.items.count == 3 && pathsUnder(batch, new),
              "沿用原来那一场（不是空场次），照片路径改到新位置",
              "\(batch.sessionDir.lastPathComponent) \(batch.items.count)")
        check(batch.overrides["DSCF0001"] == .pick, "改判还在")

        let goneNew = root.appendingPathComponent("移除过改名")
        try? fm.moveItem(at: gone, to: goneNew)
        check(batch.switchSession(to: goneNew) && batch.sessionDir.lastPathComponent == key(gone)
              && batch.overrides["DSCF0002"] == .pick, "从菜单移除过的（判决还留着）改名以后也找得回")

        // 同一个文件夹清空、装了另一批同名照片、又改了名：书签解析到的还是它，可照片对不上，不认。
        for photo in shoot(reused) {
            let url = reused.appendingPathComponent(photo.raw)
            var data = (try? Data(contentsOf: url)) ?? Data()
            data.append(Data(repeating: 0, count: 4096))
            try? data.write(to: url)
        }
        let reusedNew = root.appendingPathComponent("固定工作文件夹改名")
        try? fm.moveItem(at: reused, to: reusedNew)
        check(batch.switchSession(to: reusedNew) && batch.sessionDir.lastPathComponent == key(reusedNew)
              && batch.items.isEmpty, "里面换了一批照片的不认，是新的一场",
              "\(batch.sessionDir.lastPathComponent) \(batch.items.count)")
    }

    /// manifest 里只记了 id 的那一份（photos_without_results：取消时没轮到、解码失败的）也跟着换根：靠 id 记忆才叫
    /// 「仪式_DSC_0001」的那张（同名的另一张已经移走了），文件夹改名以后下一次分析照样沿用这个 id。
    private static func idOnlyRowsFollow(_ root: URL, batch: BatchStore) {
        print("== 只记了 id 的照片（photos_without_results）跟着换根，下一次分析 id 不变")
        let fm = FileManager.default
        let w = root.appendingPathComponent("只记 id 原名")
        let x = root.appendingPathComponent("只记 id 新名")
        FileSafetySelfTest.writeShoot(w, [Fake(id: "DSCF0001", raw: "DSCF0001.JPG", jpeg: true)])
        let ceremony = w.appendingPathComponent("仪式/DSC_0001.JPG")
        try? fm.createDirectory(at: ceremony.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileSafetySelfTest.tinyJPEG().write(to: ceremony)
        let manifestURL = appDataDir.appendingPathComponent("sessions/\(key(w))/manifest.json")
        let idOnlyKey = ImageLoader.PreviousIDs.idOnlyKey
        func manifest() -> [String: Any]? {
            (try? Data(contentsOf: manifestURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        if var json = manifest() {
            json[idOnlyKey] = [["id": "仪式_DSC_0001", "raw_path": ceremony.path, "decode_path": ceremony.path]]
            try? JSONSerialization.data(withJSONObject: json).write(to: manifestURL)
        }
        check(batch.switchSession(to: w) && batch.items.count == 1, "打开原来的文件夹（1 张分析过，1 张只记了 id）")
        try? fm.moveItem(at: w, to: x)
        check(batch.switchSession(to: w) && sameDir(batch.photoDir, x), "从菜单点：书签跟到改了名的文件夹")
        let json = manifest()
        let row = (json?[idOnlyKey] as? [[String: Any]])?.first ?? [:]
        func movedRight(_ field: String) -> Bool {
            guard let path = row[field] as? String else { return false }
            return under(path, x) && path.hasSuffix("/仪式/DSC_0001.JPG") && fm.fileExists(atPath: path)
        }
        check(movedRight("raw_path") && movedRight("decode_path") && row["id"] as? String == "仪式_DSC_0001",
              "photos_without_results 那一行的 raw_path / decode_path 也改到新位置", "\(row)")
        // 下一次分析起名：PreviousIDs 按改过的 manifest 建表，listPhotos 给这张的还是「仪式_DSC_0001」（不是裸的 DSC_0001）。
        let previous = ImageLoader.PreviousIDs(manifest: json, photoDir: x)
        let listed = ImageLoader.listPhotos(in: x, previous: previous)
        let stem = listed.first { $0.primaryURL.lastPathComponent == "DSC_0001.JPG" }?.stem
        check(stem == "仪式_DSC_0001", "改名以后再分析：这张沿用「仪式_DSC_0001」", stem ?? "nil")
    }

    /// 照片路径一条都换不过去（写法和 photo_dir 怎么都对不上）：不说「已改到现在的位置」，报 lastError，manifest 不动，
    /// 下次打开再试。
    private static func unmatchedNotClaimed(_ root: URL, batch: BatchStore) {
        print("== 照片路径换不过去：不说已改好，下次打开再试")
        let fm = FileManager.default
        let u = root.appendingPathComponent("对不上原名")
        let v = root.appendingPathComponent("对不上新名")
        FileSafetySelfTest.writeShoot(u, shoot(u))
        check(batch.switchSession(to: u) && batch.items.count == 3, "打开原来的文件夹")
        let manifestURL = appDataDir.appendingPathComponent("sessions/\(key(u))/manifest.json")
        if var json = (try? Data(contentsOf: manifestURL)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
           var photos = json["photos"] as? [[String: Any]] {
            for i in photos.indices {
                let name = ((photos[i]["raw_path"] as? String ?? "") as NSString).lastPathComponent
                photos[i]["raw_path"] = "/完全别处/" + name
                photos[i]["decode_path"] = "/完全别处/" + name
            }
            json["photos"] = photos
            try? JSONSerialization.data(withJSONObject: json).write(to: manifestURL)
        }
        try? fm.moveItem(at: u, to: v)
        batch.progressText = ""
        check(batch.switchSession(to: u), "从菜单点原来那一条（书签跟到新位置）")
        check((batch.lastError ?? "").contains("对不上") && !batch.progressText.contains("已改到"),
              "报照片路径对不上、没改过来，不说已改好", "\(batch.lastError ?? "nil") / \(batch.progressText)")
        check(manifestPhotoDir(key(u)) == u.path, "manifest 的 photo_dir 没改（下次打开还会再试）", manifestPhotoDir(key(u)) ?? "nil")
        check(batch.switchSession(to: u) && (batch.lastError ?? "").contains("对不上"), "再打开一次：照样再试、照样说")
    }

    // MARK: - 重新定位文件夹

    private static func relocate(_ root: URL, batch: BatchStore) {
        print("== 「重新定位文件夹…」：拷到别处、原来的删了")
        let fm = FileManager.default
        let g = root.appendingPathComponent("移动硬盘上的")
        let h = root.appendingPathComponent("NAS 上的")
        let empty = root.appendingPathComponent("选错的空文件夹")
        let sameNames = root.appendingPathComponent("同一台相机的另一场")
        let ownShoot = root.appendingPathComponent("另开过一场的同名文件夹")
        FileSafetySelfTest.writeShoot(g, shoot(g))
        stampLayer1(g)
        check(batch.switchSession(to: g) && batch.items.count == 3, "打开原来的文件夹")
        batch.setOverride("DSCF0001", .pick)
        try? fm.copyItem(at: g, to: h)
        try? fm.removeItem(at: g)
        try? fm.createDirectory(at: empty, withIntermediateDirectories: true)
        guard let row = entry(batch, key(g)) else {
            check(false, "最近场次里有这一场")
            return
        }
        check(row.bookmark.flatMap(SessionLocation.resolveQuietly) == nil, "原来的删了：书签解析不到（跨卷拷贝就是这样）")
        check(batch.switchSession(to: URL(fileURLWithPath: row.path)) && (batch.lastError ?? "").contains("重新定位"),
              "从菜单点：说文件夹不在了、提「重新定位文件夹…」", batch.lastError ?? "")
        check(batch.switchSession(to: h) && batch.sessionDir.lastPathComponent == key(h) && batch.items.isEmpty,
              "直接选拷过去的文件夹：书签对不上，是新的一场（跨卷指纹匹配是第二步）")
        check(!batch.relocateSession(row, to: empty) && (batch.lastError ?? "").contains("找不到"),
              "指给一个没有这一场照片的文件夹：不换", batch.lastError ?? "")
        check(entry(batch, key(g))?.bookmark == row.bookmark, "选错了：书签没换")
        // 同名、不是同一批照片（计数器重叠、两台同型号机身）：文件名、子文件夹全对得上，大小不一样 —— 不换，说清楚对上几张。
        for (i, rel) in ["DSCF0001.JPG", "DSCF0002.JPG", "第二机位/IMG_0003.JPG"].enumerated() {
            let url = sameNames.appendingPathComponent(rel)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(repeating: 0x42, count: 700 + i).write(to: url)
        }
        check(!batch.relocateSession(row, to: sameNames)
              && (batch.lastError ?? "").contains("找到 3 张") && (batch.lastError ?? "").contains("只有 0 张")
              && (batch.lastError ?? "").contains("3 张同名"),
              "指给一个同名文件全对得上、大小不一样的文件夹：不换，说找到 3 张、0 张是同一个", batch.lastError ?? "")
        check(entry(batch, key(g))?.bookmark == row.bookmark, "同名的另一场：书签没换")
        // 另开过一场（自己有 manifest）的同名文件夹：照样按大小比，不换。
        FileSafetySelfTest.writeShoot(ownShoot, [
            Fake(id: "DSCF0001", raw: "DSCF0001.JPG", content: Data(repeating: 0x43, count: 900)),
            Fake(id: "DSCF0002", raw: "DSCF0002.JPG", content: Data(repeating: 0x43, count: 901)),
            Fake(id: "IMG_0003", raw: "第二机位/IMG_0003.JPG", content: Data(repeating: 0x43, count: 902)),
        ])
        check(!batch.relocateSession(row, to: ownShoot) && (batch.lastError ?? "").contains("只有 0 张")
              && entry(batch, key(g))?.bookmark == row.bookmark,
              "指给另开过一场、同名不同片的文件夹：不换、书签没动", batch.lastError ?? "")
        // 一张对得上、两张同名不同片：没到八成，不换。
        let mixed = root.appendingPathComponent("混着的")
        try? fm.copyItem(at: h, to: mixed)
        try? Data(repeating: 0x44, count: 333).write(to: mixed.appendingPathComponent("DSCF0002.JPG"))
        try? Data(repeating: 0x44, count: 334).write(to: mixed.appendingPathComponent("第二机位/IMG_0003.JPG"))
        check(!batch.relocateSession(row, to: mixed) && (batch.lastError ?? "").contains("只有 1 张"),
              "3 张里只有 1 张是同一个文件：不换", batch.lastError ?? "")
        check(batch.relocateSession(row, to: h), "指给拷过去的文件夹（大小都对得上）", batch.lastError ?? "")
        check(batch.sessionDir.lastPathComponent == key(g) && batch.items.count == 3 && batch.overrides["DSCF0001"] == .pick,
              "key 不变，3 张、人工改判都在")
        check(sameDir(batch.photoDir, h) && pathsUnder(batch, h) && manifestAt(key(g), h),
              "照片路径、manifest 改到新位置", batch.items.map(\.rawPath).joined(separator: ", "))
        check(batch.progressText.contains("重新定位") && !batch.progressText.contains("两条都在"),
              "状态栏说重新定位了（新位置自己那一场没分析过，不说两条）", batch.progressText)
        let resolved = entry(batch, key(g))?.bookmark.flatMap(SessionLocation.resolveQuietly)
        check(sameDir(resolved, h), "书签换成新位置")
        // 重新定位以后再直接选它：新位置自己那一场没分析过（没有 manifest），认回原来那一场。
        check(batch.switchSession(to: h) && batch.sessionDir.lastPathComponent == key(g),
              "重新定位以后直接选新位置：认回原来那一场")
    }

    /// writeShoot 写的 layer1 没有 src_size：按真文件补上（分析引擎就是这样记的，记的是解码用的那个文件）。
    private static func stampLayer1(_ dir: URL) {
        let session = appDataDir.appendingPathComponent("sessions/\(key(dir))")
        let manifestURL = session.appendingPathComponent("manifest.json")
        let layer1URL = session.appendingPathComponent("layer1_results.json")
        func read(_ url: URL) -> [String: Any]? {
            (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        guard let photos = read(manifestURL)?["photos"] as? [[String: Any]], var layer1 = read(layer1URL),
              var results = layer1["results"] as? [[String: Any]] else {
            check(false, "给 layer1 补 src_size")
            return
        }
        var sizes: [String: Int] = [:]
        for photo in photos {
            guard let id = photo["id"] as? String, let path = photo["decode_path"] as? String,
                  let stamp = ImageLoader.FileStamp.of(URL(fileURLWithPath: path)) else { continue }
            sizes[id] = stamp.size
        }
        for i in results.indices {
            if let id = results[i]["id"] as? String, let size = sizes[id] { results[i]["src_size"] = size }
        }
        layer1["results"] = results
        try? JSONSerialization.data(withJSONObject: layer1).write(to: layer1URL)
    }

    /// 重新定位防选错的判断（纯函数）+ 指纹比对的三层（大小、修改时间、EXIF 拍摄时间）。
    private static func relocationPure(_ dir: URL) {
        print("== 重新定位防选错：判断表 + 指纹比对")
        typealias R = SessionLocation.RelocationCheck
        check(!R(sampled: 50).accepted, "一张都没找到 → 不换")
        check(R(sampled: 50, matched: 40, different: 10).accepted, "分得出的 50 张里 40 张是同一个（八成）→ 换")
        check(!R(sampled: 50, matched: 39, different: 11).accepted, "不到八成 → 不换")
        check(!R(sampled: 50, matched: 0, different: 3).accepted, "找到的同名文件全是别的照片 → 不换")
        check(R(sampled: 50, matched: 3).accepted, "只找到 3 张、都是同一个（挪了一部分）→ 换：找不到的不算反对")
        check(!R(sampled: 50, matched: 2, different: 1).accepted, "3 张里 2 张对上（不到八成）→ 不换")
        check(R(sampled: 2, matched: 2).accepted, "整场只有 2 张、都对上 → 换（至少对上 min(3, 分得出的张数)）")
        check(R(sampled: 50, unverified: 5).accepted, "很老的场次（什么都没记）：照旧按名字认")

        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let plain = dir.appendingPathComponent("没有 EXIF.JPG")
        try? FileSafetySelfTest.tinyJPEG().write(to: plain)
        let stamp = ImageLoader.FileStamp(size: 1000, mtime: 1_700_000_000)
        check(SessionLocation.sameFile(stamp, at: plain, layer1: ["src_size": 1000], captureTime: nil) == true, "记了大小：一样 → 同一个")
        check(SessionLocation.sameFile(stamp, at: plain, layer1: ["src_size": 1001, "src_mtime": 1_700_000_000.0],
                                       captureTime: nil) == false, "记了大小：不一样 → 不是（时间对得上也不算）")
        check(SessionLocation.sameFile(stamp, at: plain, layer1: ["src_mtime": 1_700_000_001.5], captureTime: nil) == true,
              "没记大小：修改时间差 2 秒以内 → 同一个")
        check(SessionLocation.sameFile(stamp, at: plain, layer1: ["src_mtime": 1_600_000_000.0], captureTime: nil) == false,
              "没记大小：修改时间对不上、也没有 EXIF → 不是")
        check(SessionLocation.sameFile(stamp, at: plain, layer1: nil, captureTime: "2026-03-21T10:00:00") == nil,
              "什么都没记、文件里也没有拍摄时间 → 分不出")
        let tagged = dir.appendingPathComponent("带 EXIF.JPG")
        writeJPEG(tagged, dateTimeOriginal: "2026:03:21 10:00:00")
        check(SessionLocation.exifCaptureTime(tagged) == "2026-03-21T10:00:00", "只读文件头拿 EXIF 拍摄时间，写成 capture_time 的写法",
              SessionLocation.exifCaptureTime(tagged) ?? "nil")
        check(SessionLocation.sameFile(stamp, at: tagged, layer1: nil, captureTime: "2026-03-21T10:00:00") == true,
              "没记大小、时间：EXIF 拍摄时间一样 → 同一个")
        check(SessionLocation.sameFile(stamp, at: tagged, layer1: ["src_mtime": 1_600_000_000.0],
                                       captureTime: "2026-03-21T10:00:00") == true,
              "修改时间变了（拷贝没保留）、拍摄时间一样 → 同一个")
        check(SessionLocation.sameFile(stamp, at: tagged, layer1: nil, captureTime: "2026-03-22T09:00:00") == false,
              "拍摄时间不一样 → 不是")
        check(SessionLocation.sameFile(stamp, at: tagged, layer1: ["src_size": 999], captureTime: "2026-03-21T10:00:00") == true,
              "大小变了（别的软件往 JPEG 里写过元数据）、拍摄时间一样 → 还算同一个")
        check(SessionLocation.sameFile(stamp, at: tagged, layer1: ["src_size": 999], captureTime: "2026-03-22T09:00:00") == false,
              "大小变了、拍摄时间也不一样 → 不是")
        // 大小一样也要比拍摄时间（优化分析 NR3）：未压缩的 RAF / ARW 基本定长，同一台机身另一场的同名 RAW 一字节不差。
        check(SessionLocation.sameFile(stamp, at: tagged, layer1: ["src_size": 1000], captureTime: "2026-03-22T09:00:00") == false,
              "大小一样、拍摄时间不一样 → 不是（以前大小一样就算）")
        check(SessionLocation.sameFile(stamp, at: tagged, layer1: ["src_size": 1000], captureTime: "2026-03-21T10:00:00") == true,
              "大小一样、拍摄时间也一样 → 同一个")
        check(SessionLocation.sameFile(stamp, at: plain, layer1: ["src_size": 1000], captureTime: "2026-03-21T10:00:00") == true,
              "大小一样、文件头里读不到拍摄时间（没有 EXIF / ImageIO 不认的格式）→ 照旧按大小算")
    }

    /// 一张带 EXIF DateTimeOriginal 的小 JPEG 的字节（重新定位用：日期串换成一样长的另一个，大小一字节不差）。
    private static func exifJPEGData(dateTimeOriginal: String) -> Data {
        let data = NSMutableData()
        guard let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return Data() }
        let exif: [CFString: Any] = [kCGImagePropertyExifDateTimeOriginal: dateTimeOriginal]
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyExifDictionary: exif] as CFDictionary)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    /// `data` 里所有的 `from` 换成一样长的 `to`（大小不变）。
    private static func replacingAll(_ data: Data, _ from: String, _ to: String) -> Data {
        let a = Data(from.utf8), b = Data(to.utf8)
        guard a.count == b.count, !a.isEmpty else { return data }
        var out = data
        var start = out.startIndex
        while let hit = out.range(of: a, in: start..<out.endIndex) {
            out.replaceSubrange(hit, with: b)
            start = hit.upperBound
        }
        return out
    }

    /// 重新定位：同名、大小一字节不差、拍摄时间不一样（纯 RAW 场次选错文件夹）→ 不换；拍摄时间也一样（真的拷过去的）→ 换。
    private static func relocateSameSize(_ root: URL, batch: BatchStore) {
        print("== 重新定位：同名同大小、拍摄时间不一样的不认（优化分析 NR3）")
        let fm = FileManager.default
        let g = root.appendingPathComponent("纯 RAW 的一场")
        let h = root.appendingPathComponent("拷到 NAS 上的")
        let other = root.appendingPathComponent("同一台机身另一场同名同大小的")
        // manifest 的 capture_time 是 2026-03-21T10:0i:00（writeShoot 按第几张记），文件头里的 EXIF 拍摄时间写成一样的。
        let rels = ["DSCF0001.JPG", "DSCF0002.JPG", "第二机位/IMG_0003.JPG"]
        let ids = ["DSCF0001", "DSCF0002", "IMG_0003"]
        let fakes = rels.indices.map { i in
            Fake(id: ids[i], raw: rels[i], content: exifJPEGData(dateTimeOriginal: "2026:03:21 10:0\(i):00"))
        }
        FileSafetySelfTest.writeShoot(g, fakes)
        stampLayer1(g)
        check(batch.switchSession(to: g) && batch.items.count == 3, "打开原来的文件夹")
        try? fm.copyItem(at: g, to: h)
        // 另一场：同名、同大小（日期串换成一样长的），拍摄时间是另一天。
        for rel in rels {
            guard let data = try? Data(contentsOf: g.appendingPathComponent(rel)) else { continue }
            let url = other.appendingPathComponent(rel)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? replacingAll(data, "2026:03:21", "2026:04:22").write(to: url)
        }
        let sizes = rels.map { rel in [g, other].map { ImageLoader.FileStamp.of($0.appendingPathComponent(rel))?.size } }
        let times = rels.map { rel in [g, other].map { SessionLocation.exifCaptureTime($0.appendingPathComponent(rel)) } }
        check(sizes.allSatisfy { $0[0] != nil && $0[0] == $0[1] } && times.allSatisfy { $0[0] != nil && $0[1] != nil && $0[0] != $0[1] },
              "（对照）另一场的 3 张和原来的同名、大小一字节不差，EXIF 拍摄时间不一样", "\(sizes) \(times)")
        try? fm.removeItem(at: g)
        guard let row = entry(batch, key(g)) else {
            check(false, "最近场次里有这一场")
            return
        }
        check(!batch.relocateSession(row, to: other) && (batch.lastError ?? "").contains("只有 0 张")
              && (batch.lastError ?? "").contains("3 张同名"),
              "指给同名同大小、拍摄时间不一样的文件夹：不换（以前大小一样就认）", batch.lastError ?? "")
        // 原来的文件夹已经删了（identity 取不到），按 manifest 里写的路径比。
        check(entry(batch, key(g))?.bookmark == row.bookmark && manifestPhotoDir(key(g)) == g.path,
              "没换：书签、manifest 都还指着原来的位置", manifestPhotoDir(key(g)) ?? "nil")
        check(batch.relocateSession(row, to: h) && sameDir(batch.photoDir, h) && manifestAt(key(g), h),
              "指给真拷过去的（大小、拍摄时间都对得上）：换", batch.lastError ?? "")
    }

    /// 一张带 EXIF DateTimeOriginal 的小 JPEG。
    private static func writeJPEG(_ url: URL, dateTimeOriginal: String) {
        guard let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        let exif: [CFString: Any] = [kCGImagePropertyExifDateTimeOriginal: dateTimeOriginal]
        let props: [CFString: Any] = [kCGImagePropertyExifDictionary: exif]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    // MARK: - 实时桥

    /// 子线程上跑完的结果放这里，主线程转 run loop 等它（PreviewJob.run 是 async）。
    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String: Any]?
        var value: [String: Any]? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    private static func runPreview(_ job: PreviewJob) -> [String: Any] {
        let box = ResultBox()
        let sendable = LiveBox(job)
        Task.detached { box.value = await sendable.value.run() }
        FileSafetySelfTest.waitUntil(20) { box.value != nil }
        return box.value ?? [:]
    }

    /// 先在 GUI 里打开挪了的文件夹（书签跟过去、manifest 的照片路径改到新位置，新位置当成受保护的：桌面、外置盘），切到
    /// 别的场次，实时桥再按登记的旧路径打开：照片文件夹还是旧路径（不受保护），可要读的原图在新位置 —— 预览要按受保护处理、
    /// 一次都不碰原图；app_open_session 按 manifest 的 photo_dir 也认得出挪进了受保护位置。
    private static func liveBridgeAfterGUIRebase(_ root: URL, batch: BatchStore) {
        print("== GUI 先打开挪了的文件夹、实时桥再按旧路径打开：要读的原图在受保护位置，不读")
        let fm = FileManager.default
        let k = root.appendingPathComponent("挪前")
        let m = root.appendingPathComponent("挪进受保护位置")
        let other = root.appendingPathComponent("别的场次")
        FileSafetySelfTest.writeShoot(k, shoot(k))
        FileSafetySelfTest.writeShoot(other, [Fake(id: "OTHER", raw: "OTHER.JPG", jpeg: true)])
        let previews = appDataDir.appendingPathComponent("sessions/\(key(k))/previews")
        try? fm.createDirectory(at: previews, withIntermediateDirectories: true)
        for id in ["DSCF0001", "DSCF0002", "IMG_0003"] {
            try? FileSafetySelfTest.tinyJPEG().write(to: previews.appendingPathComponent(id + ".jpg"))
        }
        check(batch.switchSession(to: k) && batch.items.count == 3, "打开原来的文件夹")
        try? fm.moveItem(at: k, to: m)
        check(batch.switchSession(to: k) && pathsUnder(batch, m), "GUI 从菜单点：书签跟到新位置，照片路径改过去")
        check(batch.switchSession(to: other), "切到别的场次")
        check(batch.switchSession(to: k, followBookmark: false) && batch.photoDir?.path == k.path,
              "实时桥按登记的路径打开：照片文件夹停在旧路径上")
        // 新位置本身和它下面的都算受保护（under 只认「下面的」，文件夹本身补一个 /）。
        let isProtected: (String) -> Bool = { under($0.hasSuffix("/") ? $0 : $0 + "/", m) }
        let folder = batch.photoDir?.path ?? ""
        let items = batch.items
        check(!isProtected(folder) && items.count == 3 && items.allSatisfy { isProtected($0.decodePath) },
              "照片文件夹（旧路径）不受保护，可网格里的原图路径都在受保护的新位置", items.map(\.decodePath).joined(separator: ", "))
        let protected = LiveHandlers.previewReadsProtected(folder: folder, items: items, isProtected: isProtected)
        check(protected, "cull.preview 按要读的照片路径判：受保护")
        let recorded = LiveHandlers.recordedPhotoDir(dataDir: appDataDir, key: key(k))
        check(recorded.map(isProtected) == true, "app_open_session 读 manifest 的 photo_dir：在受保护的新位置（回 protected_location）",
              recorded ?? "nil")
        check(LiveHandlers.recordedPhotoDir(dataDir: appDataDir, key: key(other)).map(isProtected) == false,
              "没挪过的场次：photo_dir 不受保护，照常打开")

        let opensBefore = LiveImages.originalOpens.snapshot.count
        let big = runPreview(PreviewJob(items: [items[0]], face: false, edge: 2048, protected: protected,
                                        budget: 600 * 1024, gone: LiveFlag()))
        let bigImage = (big["images"] as? [[String: Any]])?.first ?? [:]
        let bigWarnings = (big["warnings"] as? [[String: Any]] ?? []).compactMap { $0["code"] as? String }
        check(bigImage["source"] as? String == "preview" && bigWarnings.contains("protected_location"),
              "max_edge 2048：给 1024 预览、warning protected_location", "\(bigImage["source"] ?? "nil") \(bigWarnings)")
        let face = runPreview(PreviewJob(items: [items[1]], face: true, edge: 1024, protected: protected,
                                         budget: 600 * 1024, gone: LiveFlag()))
        let faceImage = (face["images"] as? [[String: Any]])?.first
        let faceFailed = ((face["failed"] as? [[String: Any]])?.first?["reason"] as? String) ?? ""
        let faceOK = faceImage?["source"] as? String == "preview" || faceFailed.contains("受保护位置")
        check(faceOK, "crop=face：在预览上裁（或者说受保护位置不读原图）", "\(face)")
        // 联系表走同一个判断：预览文件没有的那张是灰块、不去读原图
        try? fm.removeItem(at: previews.appendingPathComponent("IMG_0003.jpg"))
        func sheet(_ items: [BatchItem], protected: Bool, seconds: Double) -> ContactSheetJob.Output {
            ContactSheetJob(items: items, face: true, protected: protected, budget: 600 * 1024, originalSeconds: seconds, gone: LiveFlag()).run()
        }
        let guarded = sheet(items, protected: protected, seconds: 12)
        check(guarded.image != nil && guarded.failed == ["IMG_0003"], "联系表：受保护位置里预览没有的那张是灰块，其余照常", "\(guarded.failed)")
        check(LiveImages.originalOpens.snapshot.count == opensBefore, "一次都没去打开原图（originalOpens 没多记）",
              "\(LiveImages.originalOpens.snapshot.recent.suffix(2))")
        // 不受保护、预览没有：从原图补；解原图的时间用完了（RAW 很慢）就不再读，说清楚是哪几张
        let normal = sheet(items, protected: false, seconds: 12)
        let codes = normal.warnings.compactMap { $0["code"] as? String }
        check(normal.failed.isEmpty && codes == ["preview_file_missing"], "联系表：不受保护的从原图补上", "\(normal.failed) \(codes)")
        let slow = sheet(items, protected: false, seconds: 0)
        let slowText = slow.warnings.filter { $0["code"] as? String == "original_skipped" }.compactMap { $0["message"] as? String }.joined()
        check(slow.image != nil && slow.failed == ["IMG_0003"] && slowText.contains("IMG_0003"), "联系表：解原图的时间用完，剩下的不读、点名说",
              "\(slow.failed) \(slow.warnings)")
    }

    private static func liveBridgeDoesNotFollow(_ root: URL, batch: BatchStore) {
        print("== 实时桥（followBookmark: false）不跟书签、不认回、不改路径")
        let fm = FileManager.default
        let i = root.appendingPathComponent("实时桥原名")
        let j = root.appendingPathComponent("实时桥新名")
        FileSafetySelfTest.writeShoot(i, shoot(i))
        check(batch.switchSession(to: i) && batch.items.count == 3, "打开原来的文件夹")
        try? fm.moveItem(at: i, to: j)
        check(batch.switchSession(to: i, followBookmark: false), "实时桥按登记的路径打开")
        check(batch.photoDir?.path == i.path && (batch.lastError ?? "").contains("已不存在"),
              "停在登记的路径上，说文件夹不在了", batch.lastError ?? "")
        check(manifestPhotoDir(key(i)) == i.path, "manifest 没改")
        // 上面那几条靠的是 restoreAccess 原来就有的闸（挪走了的原路径不存在，认回、改写本来就不会动手）。下面两条要
        // switchSession 里那两道 followBookmark 闸自己挡：去掉任一道都会变红。
        // 认回闸：实时桥直接给新路径 j（key(j) 下没有分析结果，最近场次里 i 那一条的书签解析到的就是 j）—— 不认回 i 那一场。
        check(batch.switchSession(to: j, followBookmark: false) && batch.sessionDir.lastPathComponent == key(j)
              && batch.items.isEmpty,
              "实时桥给新路径：不认回原来那一场（按 key(新路径) 开，空的）", batch.sessionDir.lastPathComponent)
        check(manifestPhotoDir(key(i)) == i.path, "认回闸：原来那一场的 manifest 没动")
        // 改写闸：GUI 先从菜单点开（书签跟到 j，manifest 改到 j），原路径上又建了一个空文件夹，实时桥再按原路径打开 ——
        // 不能把 manifest 改回原路径。
        check(batch.switchSession(to: i) && manifestAt(key(i), j), "GUI 从菜单点：manifest 改到新位置")
        try? fm.createDirectory(at: i, withIntermediateDirectories: true)
        batch.progressText = ""
        check(batch.switchSession(to: i, followBookmark: false) && batch.photoDir?.path == i.path
              && batch.sessionDir.lastPathComponent == key(i),
              "原路径又有了（空的）文件夹，实时桥按原路径打开：停在原路径、key 不变")
        check(manifestAt(key(i), j) && !batch.progressText.contains("挪过"),
              "改写闸：manifest 还指着新位置，没被改回原路径", "\(manifestPhotoDir(key(i)) ?? "nil") / \(batch.progressText)")
    }
}

// MARK: - 存储卡当一场打开（S07）

extension SessionMoveSelfTest {
    private static func cardTable(_ dir: URL) {
        print("== 存储卡判断表（纯函数）+ 真读一个系统盘上的 DCIM")
        let card = CardVolumeFacts(removable: true, ejectable: true, rootFileSystem: false, local: true,
                                   volumePath: "/Volumes/EOS_DIGITAL", name: "EOS_DIGITAL")
        let ssd = CardVolumeFacts(removable: false, ejectable: true, rootFileSystem: false, local: true,
                                  volumePath: "/Volumes/T7", name: "T7")
        let system = CardVolumeFacts(removable: false, ejectable: false, rootFileSystem: true, local: true,
                                     volumePath: "/", name: "Macintosh HD")
        let nas = CardVolumeFacts(removable: false, ejectable: true, rootFileSystem: false, local: false,
                                  volumePath: "/Volumes/photo", name: "photo")
        let fixedDisk = CardVolumeFacts(removable: false, ejectable: false, rootFileSystem: false, local: true,
                                        volumePath: "/Volumes/Data2", name: "Data2", internalBus: true, fileSystem: "exfat")
        // CFexpress Type B + 读卡器，照抄用户那张 LUMIX 卡的真值（2026-12-01）。
        let cfe = CardVolumeFacts(removable: false, ejectable: false, rootFileSystem: false, local: true,
                                  volumePath: "/Volumes/LUMIX", name: "LUMIX", internalBus: false, fileSystem: "exfat")
        func kind(_ path: String, child: Bool = false, _ facts: CardVolumeFacts?) -> CardSessionCheck.Kind {
            CardImporter.classifyCardSession(path: path, hasDCIMChild: child, facts: facts).kind
        }
        let full = CardImporter.classifyCardSession(path: "/Volumes/EOS_DIGITAL/DCIM/100CANON", hasDCIMChild: false, facts: card)
        check(full == CardSessionCheck(kind: .card, name: "EOS_DIGITAL", root: "/Volumes/EOS_DIGITAL"),
              "卡上的 DCIM/100CANON → 是卡，带卡名和挂载点", "\(full)")
        check(kind("/Volumes/EOS_DIGITAL/DCIM", card) == .card, "卡上的 DCIM 本身 → 是卡")
        check(kind("/Volumes/EOS_DIGITAL/dcim/100CANON", card) == .card, "小写 dcim 也认")
        check(kind("/Volumes/EOS_DIGITAL", child: true, card) == .card, "打开的是卡的根（下面有 DCIM）→ 是卡")
        check(kind("/Volumes/EOS_DIGITAL", child: false, card) == .no, "可移除盘的根、下面没有 DCIM → 不是")
        check(kind("/Volumes/T7/项目/0321", ssd) == .no, "外置 SSD 上的工作文件夹（路径里没有 DCIM）→ 不是")
        check(kind("/Volumes/T7/备份/DCIM/100CANON", ssd) == .no, "外置 SSD 上备份的 DCIM（不在卷根下）→ 不是")
        check(kind("/Volumes/T7/备份", child: true, ssd) == .no, "外置 SSD 上的文件夹、下面有 DCIM（不是卷根）→ 不是")
        check(kind("/Volumes/T7/DCIM/100CANON", ssd) == .card, "可推出的盘、卷根下就是 DCIM（读卡器里的卡就是这样）→ 当卡挡")
        check(kind("/Users/x/Pictures/卡备份/DCIM/100CANON", system) == .no, "系统盘上拷出来的 DCIM → 不是")
        check(kind("/Volumes/photo/DCIM/100CANON", nas) == .no, "网络卷上的 DCIM → 不是")
        check(kind("/Volumes/Data2/DCIM/100CANON", fixedDisk) == .no, "不可移除、不可推出的内置第二块盘 → 不是")
        check(CardImporter.classifyCardSession(path: "/Volumes/LUMIX/DCIM/100_PANA", hasDCIMChild: false, facts: cfe)
              == CardSessionCheck(kind: .card, name: "LUMIX", root: "/Volumes/LUMIX"),
              "CFexpress 卡（外接的固定磁盘，不可移除也不可推出）→ 是卡，带卡名和挂载点")
        check(kind("/Volumes/LUMIX", child: true, cfe) == .card, "打开的是 CFexpress 卡的根 → 是卡")
        check(kind("/Volumes/LUMIX/项目/0321", cfe) == .no, "外接固定盘上的工作文件夹（路径里没有 DCIM）→ 不是")
        check(kind("/Volumes/LUMIX/备份/DCIM/100_PANA", cfe) == .no, "外接固定盘上备份的 DCIM（不在卷根下）→ 不是")
        // 插卡认卡和上面的写保护用同一条：真的建文件夹、编卷属性，走 cardVolume 本身。
        let mount = dir.appendingPathComponent("LUMIX")
        let empty = dir.appendingPathComponent("没有DCIM")
        try? FileManager.default.createDirectory(at: mount.appendingPathComponent("DCIM/100_PANA"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        func detect(_ root: URL, _ facts: CardVolumeFacts) -> CardImporter.Volume? {
            CardImporter.volumeFactsOverride = { _ in facts }
            defer { CardImporter.volumeFactsOverride = nil }
            return CardImporter.cardVolume(at: root)
        }
        let found = detect(mount, cfe)
        check(found?.name == "LUMIX" && found?.root == mount, "插上 CFexpress 卡：认得出来，带卡名", "\(String(describing: found))")
        check(detect(empty, cfe) == nil, "外接固定盘、根目录没有 DCIM：不认")
        check(detect(mount, card) != nil, "普通的可移除卡：照样认")
        // 只录视频的卡没有 DCIM：靠相机录视频建的文件夹认。CRM / Cinema 这种普通硬盘上也会有的名字不算。
        for (folder, yes) in [("PRIVATE/M4ROOT/CLIP", true), ("M4ROOT/CLIP", true), ("XDROOT/Clip", true), ("XFVC/REEL_0001", true),
                              ("PRIVATE/AVCHD/BDMV", true), ("MP_ROOT/100ANV01", true), ("CONTENTS/CLIPS001", true),
                              ("Private/照片", false), ("CRM/客户", false), ("Cinema/电影", false), ("Contents/MacOS", false)] {
            let root = dir.appendingPathComponent("只有视频-" + folder.replacingOccurrences(of: "/", with: "-"))
            try? FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
            check((detect(root, card) != nil) == yes, "没有 DCIM、有 \(folder) 的可移除卡：\(yes ? "认" : "不认")")
        }
        var variants: [(String, CardVolumeFacts, Bool)] = [
            ("可推出的盘", ssd, true), ("内置的第二块盘", fixedDisk, false), ("系统盘", system, false), ("网络卷", nas, false),
        ]
        for (fs, yes) in [("msdos", true), ("lifs", true), ("apfs", false), ("hfs", false), ("ntfs", false)] {
            var f = cfe
            f.fileSystem = fs
            variants.append(("外接固定盘、\(fs)", f, yes))
        }
        var noFS = cfe
        noFS.fileSystem = nil
        variants.append(("外接固定盘、文件系统读不出来", noFS, true))
        var noBus = cfe
        noBus.internalBus = nil
        variants.append(("固定盘、说不清内置还是外接", noBus, false))
        for (label, facts, yes) in variants {
            let detected = detect(mount, facts) != nil
            let guarded = CardImporter.classifyCardSession(path: (facts.volumePath ?? "") + "/DCIM/100_PANA",
                                                           hasDCIMChild: false, facts: facts).kind == .card
            check(detected == yes && guarded == yes, "\(label)、根目录有 DCIM：认卡和写保护都\(yes ? "算" : "不算")",
                  "认卡 \(detected)、写保护 \(guarded)")
        }
        check(kind("/Volumes/EOS_DIGITAL/DCIM/100CANON", nil) == .maybe, "卷属性整个读不出来 → 可能是卡（照样挡）")
        var noRemovable = card
        noRemovable.removable = nil
        noRemovable.ejectable = nil
        check(kind("/Volumes/EOS_DIGITAL/DCIM", noRemovable) == .maybe, "可不可移除读不出来 → 可能是")
        var noRoot = card
        noRoot.rootFileSystem = nil
        check(kind("/Volumes/EOS_DIGITAL/DCIM", noRoot) == .maybe, "是不是系统盘读不出来 → 可能是")
        var noMount = card
        noMount.volumePath = nil
        check(kind("/Volumes/EOS_DIGITAL/DCIM", noMount) == .maybe, "挂载点读不出来 → 可能是")
        check(kind("/Users/x/Pictures/0321", nil) == .no, "路径里没有 DCIM：不看卷属性，直接不是")
        let maybe = CardImporter.classifyCardSession(path: "/Volumes/EOS_DIGITAL/DCIM", hasDCIMChild: false, facts: nil)
        check(maybe.blocksWrites && maybe.subject.contains("像是在存储卡上"), "「可能是」也挡写，话里说「像是」", maybe.subject)
        check(full.subject == "这是存储卡「EOS_DIGITAL」上的文件夹", "是卡：话里带卡名", full.subject)

        let check1 = CardSessionCheck(kind: .card, name: "EOS_DIGITAL", root: "/Volumes/EOS_DIGITAL")
        check(check1.contains(URL(fileURLWithPath: "/Volumes/EOS_DIGITAL/导出JPG"), photoDir: nil), "导出目标在卡上 → 在")
        check(check1.contains(URL(fileURLWithPath: "/Volumes/EOS_DIGITAL"), photoDir: nil), "卡的根本身 → 在")
        check(!check1.contains(URL(fileURLWithPath: "/Users/x/Pictures/导出"), photoDir: nil), "电脑上的文件夹 → 不在")
        check(!check1.contains(URL(fileURLWithPath: "/Volumes/EOS_DIGITAL_2/导出"), photoDir: nil), "名字带同样前缀的另一张卡 → 不在")
        check(!CardSessionCheck.no.contains(URL(fileURLWithPath: "/Volumes/EOS_DIGITAL/x"), photoDir: nil), "不是卡的场次什么都不挡")

        // 真读：数据目录在系统盘上，DCIM/100CANON 也不算卡（不编卷属性）。
        let real = dir.appendingPathComponent("DCIM/100CANON")
        try? FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let facts = CardImporter.volumeFacts(of: real)
        check(facts?.rootFileSystem == true, "真读卷属性：数据目录在系统盘上", "\(String(describing: facts))")
        check(facts?.fileSystem == "apfs", "真读卷属性：系统盘的文件系统是 apfs（statfs）", facts?.fileSystem ?? "nil")
        check(CardImporter.cardVolume(at: dir) == nil, "真读：下面有 DCIM 的系统盘文件夹，插卡认卡也不认")
        check(CardImporter.cardSession(for: real) == .no, "真读：系统盘上的 DCIM/100CANON 不算卡")
        check(CardImporter.cardSession(for: dir) == .no, "真读：下面有 DCIM 的系统盘文件夹不算卡")
    }

    private static func cardSession(_ root: URL, model: AppModel) {
        print("== 存储卡当一场打开：移废片、写 XMP、高 ISO、导出到卡上、复制原片、水印导出、拼图默认目录和「选择…」都不写卡（编的卷属性）")
        let fm = FileManager.default
        let batch = model.batch
        let collage = model.collage
        let card = root.appendingPathComponent("EOS_DIGITAL")
        let dcim = card.appendingPathComponent("DCIM/100CANON")
        let ssd = root.appendingPathComponent("T7")
        let off = root.appendingPathComponent("电脑上")
        try? fm.createDirectory(at: off, withIntermediateDirectories: true)
        FileSafetySelfTest.writeShoot(dcim, [
            Fake(id: "IMG_0001", raw: "IMG_0001.JPG", iso: 6400, jpeg: true),
            Fake(id: "IMG_0002", raw: "IMG_0002.CR3", iso: 6400),
            Fake(id: "IMG_0003", raw: "IMG_0003.JPG", jpeg: true),
        ])
        let cardPath = card.path
        let ssdPath = ssd.path
        let cfe = root.appendingPathComponent("LUMIX")
        let cfePath = cfe.path
        CardImporter.volumeFactsOverride = { url in
            let path = url.standardizedFileURL.path
            // CFexpress 卡：外接的固定磁盘，不可移除也不可推出。
            if path.hasPrefix(cfePath + "/") || path == cfePath {
                return CardVolumeFacts(removable: false, ejectable: false, rootFileSystem: false, local: true,
                                       volumePath: cfePath, name: "LUMIX", internalBus: false, fileSystem: "exfat")
            }
            if path.hasPrefix(cardPath + "/") || path == cardPath {
                return CardVolumeFacts(removable: true, ejectable: true, rootFileSystem: false, local: true,
                                       volumePath: cardPath, name: "EOS_DIGITAL")
            }
            if path.hasPrefix(ssdPath + "/") || path == ssdPath {
                return CardVolumeFacts(removable: false, ejectable: true, rootFileSystem: false, local: true,
                                       volumePath: ssdPath, name: "T7")
            }
            return nil
        }
        defer { CardImporter.volumeFactsOverride = nil }
        func cardListing() -> [String] {
            (fm.subpaths(atPath: card.path) ?? []).sorted()
        }

        check(batch.switchSession(to: dcim) && batch.items.count == 3, "打开卡上的 DCIM/100CANON：3 张")
        check(batch.cardSession == CardSessionCheck(kind: .card, name: "EOS_DIGITAL", root: cardPath) && batch.isCardSession,
              "认出是存储卡「EOS_DIGITAL」", "\(batch.cardSession)")
        check(batch.defaultJPEGExportFolder == nil, "没有默认的「导出JPG/」（导出到 / 精华按钮灰掉）")
        batch.setOverride("IMG_0001", .pick)
        batch.setOverride("IMG_0003", .reject)
        // 万一闸失效：要移的那张原片先删掉，trashRejects 一张都移不动，不会真的往废纸篓里放东西。
        try? fm.removeItem(at: dcim.appendingPathComponent("IMG_0003.JPG"))
        let before = cardListing()

        batch.trashRejects()
        FileSafetySelfTest.wait(batch)
        check((batch.lastError ?? "").contains("存储卡") && (batch.lastError ?? "").contains(".Trashes") && batch.items.count == 3,
              "移废片：不移，说卡自己的 .Trashes 格式化就没了", batch.lastError ?? "")
        batch.exportXMP(.all)
        FileSafetySelfTest.wait(batch)
        check((batch.lastError ?? "").contains("不带 .xmp") && !cardListing().contains { $0.hasSuffix(".xmp") },
              "写 XMP：不写，说正式导入不带 .xmp", batch.lastError ?? "")
        batch.exportHighISORaws(minISO: 3200, keepersOnly: false)
        FileSafetySelfTest.wait(batch)
        check((batch.lastError ?? "").contains("高 ISO")
              && !fm.fileExists(atPath: dcim.appendingPathComponent(ImageLoader.denoiseSubfolder).path),
              "高 ISO 复制：不复制、没建「高ISO降噪/」", batch.lastError ?? "")
        let options = DeliveryOptions.jpegExport(legacyMaxPixel: 1024, legacyQuality: 0.85)
        let onCard = card.appendingPathComponent("导出")
        batch.exportJPEGs(to: onCard, includeUsable: true, options: options)
        FileSafetySelfTest.wait(batch)
        check((batch.lastError ?? "").contains("导出目标") && !fm.fileExists(atPath: onCard.path),
              "导出 JPG 选了卡上的文件夹：不导、没建", batch.lastError ?? "")
        batch.exportHighlights(count: 5, into: card.appendingPathComponent("精华"), options: options)
        FileSafetySelfTest.wait(batch)
        check((batch.lastError ?? "").contains("导出目标") && !fm.fileExists(atPath: card.appendingPathComponent("精华").path),
              "精华导到卡上：不导", batch.lastError ?? "")
        // 选片确认表（菜单「导出选片确认表」和无头 --proof-sheet 走同一个 exportContactSheet）：存到卡上的不写、不记表
        let sheetsBefore = batch.proofSheets.count
        for target in [card.appendingPathComponent("确认表.html"), dcim.appendingPathComponent("确认表.html")] {
            batch.exportContactSheet(to: target, includeUsable: true)
            FileSafetySelfTest.wait(batch)
            let name = String(target.path.dropFirst(cardPath.count))
            check((batch.lastError ?? "").contains("导出目标") && !fm.fileExists(atPath: target.path)
                  && batch.proofSheets.count == sheetsBefore,
                  "选片确认表存到卡上的「\(name)」：不写、不记表", batch.lastError ?? "")
        }
        // 复制原片到…：面板以前从拍摄文件夹旁边（卡的 DCIM）开，卡上的目标照收（原片副本、精修要求.csv 都写在卡上）。
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        let startFresh = batch.copyPanelStartFolder
        check(batch.lastCopyDestination == nil && startFresh != nil && startFresh == pictures
              && !(startFresh?.path ?? "").hasPrefix(cardPath),
              "复制原片的面板：卡上的一场不从卡的 DCIM 开，从「图片」开", startFresh?.path ?? "nil")
        for target in [card.appendingPathComponent("DCIM"), card.appendingPathComponent("DCIM/精修"),
                       dcim.appendingPathComponent("精修")] {
            batch.copyOriginals(["IMG_0001"], to: target)
            FileSafetySelfTest.wait(batch)
            let name = String(target.path.dropFirst(cardPath.count))
            check((batch.lastError ?? "").contains("存储卡") && batch.lastCopyDestination == nil
                  && !fm.fileExists(atPath: target.appendingPathComponent("IMG_0001.JPG").path),
                  "复制原片到卡上的「\(name)」：不复制、不记成下次的目标", batch.lastError ?? "nil")
        }
        check(!(batch.lastError ?? "").contains("_精修"), "　…… 不叫人在旁边新建「_精修」（旁边也在卡上）", batch.lastError ?? "")
        // 老版本记下的卡上目标：面板不从那儿开。
        let record = batch.sessionDir.appendingPathComponent("copy_originals.json")
        try? JSONEncoder().encode(["dest": card.appendingPathComponent("DCIM/精修").path]).write(to: record)
        check(batch.lastCopyDestination != nil && batch.copyPanelStartFolder == pictures,
              "上次记的复制目标在卡上：面板不从那儿开", batch.copyPanelStartFolder?.path ?? "nil")
        // 水印页（AppModel.make 接上的卡闸）：输出目录在卡上不导；在卡上的拍摄文件夹里面也不给「导出到 水印导出/」（它也在卡上）。
        let wm = model.watermark
        wm.config.frame.enabled = true
        wm.addPhotos([dcim.appendingPathComponent("IMG_0001.JPG")])
        for target in [card.appendingPathComponent("水印"), dcim.appendingPathComponent("成品")] {
            wm.outputDir = target
            wm.exportAll(shootDir: batch.photoDir, sessions: [])
            let name = String(target.path.dropFirst(cardPath.count))
            check(!wm.isExporting && (wm.lastError ?? "").contains("存储卡") && wm.folderRefusal == nil
                  && !fm.fileExists(atPath: target.path),
                  "水印导出到卡上的「\(name)」：不导、不建，不给「导出到 水印导出/」", wm.lastError ?? "nil")
        }
        let wmOff = off.appendingPathComponent("水印")
        wm.outputDir = wmOff
        for target in [card.appendingPathComponent("水印"), dcim.appendingPathComponent("成品")] {
            wm.chooseOutputDir(target, shootDir: batch.photoDir, sessions: [])
            let name = String(target.path.dropFirst(cardPath.count))
            check(wm.outputDir == wmOff && (wm.lastError ?? "").contains("存储卡") && wm.folderRefusal == nil,
                  "水印页输出目录选到卡上的「\(name)」：不换，不给「改用 水印导出/」", wm.lastError ?? "nil")
        }
        check(cardListing() == before, "卡上一个文件都没多、没少", "\(cardListing())")
        wm.chooseOutputDir(wmOff, shootDir: batch.photoDir, sessions: [])
        check(wm.outputDir == wmOff && wm.lastError == nil, "　…… 再选卡外的目录：换上，卡上那句收掉", wm.lastError ?? "")
        wm.exportAll(shootDir: batch.photoDir, sessions: [])
        let wmStarted = wm.isExporting
        FileSafetySelfTest.waitUntil(60) { !wm.isExporting }
        let wmWritten = (try? fm.contentsOfDirectory(atPath: wmOff.path)) ?? []
        check(wmStarted && wmWritten.contains { $0.lowercased().hasSuffix(".jpg") },
              "水印导出到卡外照常导", "\(wmWritten) \(wm.lastError ?? "")")
        let offCopy = off.appendingPathComponent("精修")
        batch.copyOriginals(["IMG_0001"], to: offCopy)
        FileSafetySelfTest.wait(batch)
        check(fm.fileExists(atPath: offCopy.appendingPathComponent("IMG_0001.JPG").path)
              && sameDir(batch.copyPanelStartFolder, offCopy),
              "复制原片到卡外照常复制，下次面板从那儿开", "\(batch.lastError ?? "") \(batch.copyPanelStartFolder?.path ?? "nil")")

        let offExport = off.appendingPathComponent("导出JPG")
        batch.exportJPEGs(to: offExport, includeUsable: true, options: options)
        FileSafetySelfTest.wait(batch)
        let written = (try? fm.contentsOfDirectory(atPath: offExport.path)) ?? []
        check(written.contains { $0.lowercased().hasSuffix(".jpg") }, "导出到卡外的文件夹照常导", "\(written) \(batch.lastError ?? "")")
        let sheetOff = off.appendingPathComponent("确认表.html")
        batch.exportContactSheet(to: sheetOff, includeUsable: true)
        FileSafetySelfTest.wait(batch)
        check(fm.fileExists(atPath: sheetOff.path) && batch.proofSheets.count == sheetsBefore + 1,
              "选片确认表存到卡外照常导、记表", batch.lastError ?? "")

        // 拼图：默认目录（卡上的「拼图导出/」）不给；选到卡上的不导；选到卡外的照常。
        FileSafetySelfTest.waitUntil(0.3) { false }
        model.ensureCollageAttached()
        collage.importFromBatch(ids: ["IMG_0001"], batch: batch, layout: true)
        check(FileSafetySelfTest.waitUntil { !collage.isSolving && !collage.project.pages.isEmpty }, "拼图排了一版")
        let savedOptions = collage.exportOptions
        collage.exportOptions.outputPath = nil
        check(collage.defaultOutputFolder == nil && collage.outputFolder == nil
              && (collage.exportBlockedReason ?? "").contains("存储卡"),
              "拼图默认目录在卡上：不给，导出按钮说先选卡外的目录", collage.exportBlockedReason ?? "nil")
        let collageOnCard = card.appendingPathComponent("拼图")
        collage.exportOptions.outputPath = collageOnCard.path
        let refused = collage.startExport(project: collage.project, options: collage.exportOptions, name: "卡上", reveal: false)
        check((refused ?? "").contains("导出目标") && !fm.fileExists(atPath: collageOnCard.path)
              && (collage.exportBlockedReason ?? "").contains("导出目标"),
              "拼图输出目录选到卡上：不导（AI 的 collage_export 走同一个 startExport）", refused ?? "nil")
        collage.exportOptions.outputPath = off.appendingPathComponent("拼图").path
        check(collage.exportBlockedReason == nil, "拼图输出目录选到卡外：可以导", collage.exportBlockedReason ?? "")
        // 「选择…」面板选完：选到卡上（拍摄文件夹外面 / 里面）不换、说卡上不写，不叫人点「用默认」（卡上的一场没有默认目录）
        let chosenBefore = collage.exportOptions.outputPath
        for target in [card.appendingPathComponent("拼图2"), dcim.appendingPathComponent("成品")] {
            let took = collage.chooseOutputFolder(target)
            let name = String(target.path.dropFirst(cardPath.count))
            let said = collage.lastError ?? ""
            check(!took && collage.exportOptions.outputPath == chosenBefore && said.contains("存储卡") && !said.contains("用默认"),
                  "拼图「选择…」选到卡上的「\(name)」：不换，说卡上不写、不叫人点「用默认」", said)
        }
        let offCollage = off.appendingPathComponent("拼图2")
        let tookOff = collage.chooseOutputFolder(offCollage)
        check(tookOff && collage.exportOptions.outputPath == offCollage.path && collage.lastError == nil,
              "　…… 再选卡外的：换上，卡上那句收掉", collage.lastError ?? "")
        collage.exportOptions = savedOptions
        check(cardListing() == before, "拼图这一路也没往卡上写", "\(cardListing())")

        // 外置 SSD 上的工作文件夹（可推出、没有 DCIM）、SSD 上备份的 DCIM（不在卷根）：照常是普通场次。
        let work = ssd.appendingPathComponent("项目/0321")
        FileSafetySelfTest.writeShoot(work, [Fake(id: "A", raw: "A.JPG", jpeg: true)])
        check(batch.switchSession(to: work) && !batch.isCardSession && batch.defaultJPEGExportFolder != nil,
              "外置 SSD 上的工作文件夹：不当卡，默认导出目录照常", "\(batch.cardSession)")
        let backup = ssd.appendingPathComponent("备份/DCIM/100CANON")
        FileSafetySelfTest.writeShoot(backup, [Fake(id: "B", raw: "B.JPG", jpeg: true)])
        check(batch.switchSession(to: backup) && !batch.isCardSession, "外置 SSD 上备份的 DCIM：不当卡")
        check(batch.switchSession(to: dcim) && batch.isCardSession, "切回卡上那一场：又认出是卡")
        check(batch.switchSession(to: work) && !batch.isCardSession, "切到别的场次：卡的标记跟着清掉")

        // CFexpress 卡（读卡器报成外接的固定磁盘）：认不出来的话，移废片、写 XMP 就直接落在卡上。
        let cfeDCIM = cfe.appendingPathComponent("DCIM/100_PANA")
        FileSafetySelfTest.writeShoot(cfeDCIM, [
            Fake(id: "P1000001", raw: "P1000001.JPG", jpeg: true),
            Fake(id: "P1000002", raw: "P1000002.JPG", jpeg: true),
        ])
        check(batch.switchSession(to: cfeDCIM) && batch.items.count == 2
              && batch.cardSession == CardSessionCheck(kind: .card, name: "LUMIX", root: cfePath),
              "打开 CFexpress 卡上的 DCIM/100_PANA：认出是存储卡「LUMIX」", "\(batch.cardSession)")
        batch.setOverride("P1000001", .pick)
        batch.setOverride("P1000002", .reject)
        // 同上：万一闸失效，也不往真的废纸篓里放东西。
        try? fm.removeItem(at: cfeDCIM.appendingPathComponent("P1000002.JPG"))
        let cfeBefore = (fm.subpaths(atPath: cfe.path) ?? []).sorted()
        batch.trashRejects()
        FileSafetySelfTest.wait(batch)
        check((batch.lastError ?? "").contains(".Trashes") && batch.items.count == 2,
              "　…… 移废片：不移", batch.lastError ?? "nil")
        batch.exportXMP(.all)
        FileSafetySelfTest.wait(batch)
        check((batch.lastError ?? "").contains("不带 .xmp"), "　…… 写 XMP：不写", batch.lastError ?? "nil")
        let cfeAfter = (fm.subpaths(atPath: cfe.path) ?? []).sorted()
        check(cfeAfter == cfeBefore, "　…… 卡上一个文件都没多、没少", "\(cfeAfter)")
        check(batch.switchSession(to: work) && !batch.isCardSession, "　…… 切回外置 SSD 上的工作文件夹：不当卡")

        // 水印页的「导出到 水印导出/」是在别的场次拦下的（照片所在的卡上文件夹），之后批量页换到卡上那一场再点：不换、不导。
        wm.outputDir = dcim.appendingPathComponent("成品")
        wm.exportAll(shootDir: batch.photoDir, sessions: [])
        let offered = wm.folderRefusal?.safeFolder
        check(!wm.isExporting && offered.map { under($0.path, card) } == true,
              "前提：不是卡上那一场时，卡上照片文件夹里的输出目录照旧给「导出到 水印导出/」", offered?.path ?? "nil")
        check(batch.switchSession(to: dcim) && batch.isCardSession, "　…… 批量页换到卡上那一场")
        wm.useSafeOutputDir(shootDir: batch.photoDir, sessions: [])
        check(!wm.isExporting && wm.outputDir == dcim.appendingPathComponent("成品")
              && (wm.lastError ?? "").contains("存储卡") && wm.folderRefusal == nil && cardListing() == before,
              "　…… 再点「导出到 水印导出/」：不换到卡上、不导，卡上一个文件没多", "\(wm.lastError ?? "nil") \(cardListing())")
        wm.clearPhotos()
    }
}
