import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

/// Native replacement for prepare.py's decode path: ImageIO reads every camera
/// vendor's RAW plus JPEG through one API, applies EXIF orientation during
/// thumbnail generation (kCGImageSourceCreateThumbnailWithTransform), and gives
/// us EXIF capture time without shelling out to exiftool.
enum ImageLoader {
    /// 后一行是 2026-10 存储卡导入时补的老机型 / 中画幅 RAW（尼康卡片机 NRW、索尼 SR2/SRF、哈苏 3FR/FFF、
    /// 飞思 IIQ、佳能老 CRW、爱普生 ERF、Leaf MOS、美能达 MRW、柯达 DCR、徕卡 RWL、松下/徕卡 RAW）——
    /// 只收本机 ImageIO 解得开的（CGImageSourceCopyTypeIdentifiers 里有的），解不开的不进分析。
    static let rawExtensions: Set<String> = [
        "cr2", "cr3", "nef", "arw", "raf", "orf", "dng", "rw2", "pef", "srw",
        "nrw", "sr2", "srf", "3fr", "fff", "iiq", "crw", "erf", "mos", "mrw", "dcr", "rwl", "raw",
    ]
    /// 手机图 (heic) / 截图 (png) / 扫描件 (tiff) 都交给 ImageIO 解码 — 网格空着
    /// 却说"文件夹里明明有图"的工单基本都是格式不在名单里。佳能 / 富士 / 索尼机内 HEIF 的扩展名是 .HIF。
    static let imageExtensions: Set<String> = rawExtensions.union([
        "jpg", "jpeg", "png", "heic", "heif", "hif", "tif", "tiff", "webp", "bmp", "jxl", "avif",
    ])

    /// Subfolder (inside the shoot folder) where the 高ISO RAW copies for the
    /// denoising workflow land. Excluded from listPhotos so a re-analysis of the
    /// shoot doesn't see every high-ISO frame twice.
    static let denoiseSubfolder = "高ISO降噪"

    /// Long edge for the analysis decode. Sharpness numbers scale with resolution,
    /// so this is fixed for every photo (unlike the Python layer, which used
    /// half-size RAW but full-size JPEG) — one consistent basis for the slider.
    static let analysisMaxPixel = 3072
    static let previewMaxPixel = 1024

    /// Output subfolders (inside the shoot folder) that must never be scanned
    /// as photos: the 高ISO RAW copies for denoising, and the app's own JPG /
    /// watermark exports. Without this, exporting into the shoot folder makes
    /// the next 开始分析 pick the outputs up as new "_jpg" photos.
    static let excludedSubfolders: Set<String> = [denoiseSubfolder, jpegExportSubfolder, "水印导出", collageExportSubfolder]
    static let jpegExportSubfolder = "导出JPG"
    /// 拼图 / 相册成品默认写这里（拼好的九宫格被当成新照片分析一遍就太荒唐了）。
    static let collageExportSubfolder = "拼图导出"

    /// Size + modification time of a source file, the incremental-reuse key and
    /// the "did this file change under us while we decoded it" guard.
    struct FileStamp: Equatable {
        let size: Int
        let mtime: Double
        static func of(_ url: URL) -> FileStamp? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            guard let date = attrs[.modificationDate] as? Date else { return nil }
            return FileStamp(size: size, mtime: date.timeIntervalSince1970)
        }
    }

    struct Loaded {
        /// 量指标、跑 Vision 用的分析图（色彩标签照 ImageIO 解的）。
        let image: CGImage
        /// 写预览用的同一张图：相机直出的 Adobe RGB 认回了色彩（CameraColor），画进 sRGB 预览时真转换；别的照片
        /// 就是 `image` 本身。分开两张：判决和以前一样。
        let display: CGImage
        let captureTime: Date?
        /// EXIF SubSecTimeOriginal as a fraction of a second (0 when absent):
        /// burst frames share the same whole second, this breaks the tie.
        let captureSubsec: Double
        let cameraModel: String?
        /// 机身序列号（读不到 = nil）：两台同型号机身靠它分开。
        let bodySerial: String?
        /// Shooting parameters — the photographer's own language for judging a
        /// frame ("1/60 for action, of course it's soft").
        let shutterSec: Double?
        let aperture: Double?
        let iso: Int?
        let focal35: Int?
        let lensModel: String?
    }

    /// One shutter press, one entry. Photographers often shoot RAW+JPEG: the same
    /// frame exists twice with the same stem (DSCF7207.RAF + DSCF7207.JPG). Those
    /// are paired here, NOT treated as two photos:
    /// - decodeURL: the JPEG when present (decodes faster, identical picture)
    /// - primaryURL: the RAW when present — the file the XMP sidecar belongs next
    ///   to, since Lightroom treats the RAW as the master of a RAW+JPEG pair.
    struct PhotoFile {
        /// Unique id for this shot. Filename stem normally; when the same stem
        /// appears in several subfolders (per-scene folders reusing camera
        /// numbering), the parent folder name is prefixed to keep ids unique.
        let stem: String
        let primaryURL: URL
        let decodeURL: URL
        /// 上一次的 id 是按文件大小 + 修改时间认回来的（改了名、挪了子文件夹，PreviousIDs.match 第三遍，EC-02）。
        var refound = false
        /// RAW 配着一张相机直出（JPG / HEIF）：配对那张坏了（截断、0 字节、解不开）时改从 RAW 解（AnalysisEngine）。
        var isRawPair: Bool { ImageLoader.isRawPair(raw: primaryURL.path, decode: decodeURL.path) }
    }

    /// `raw` 是 RAW、`decode` 是另一张不是 RAW 的（RAW+JPG / RAW+HEIF 一对）。
    static func isRawPair(raw: String, decode: String) -> Bool {
        raw != decode
            && rawExtensions.contains((raw as NSString).pathExtension.lowercased())
            && !rawExtensions.contains((decode as NSString).pathExtension.lowercased())
    }

    /// 扫文件夹时整个没读进来的子文件夹：里面的照片既不在网格里、也不算「解不开」，不说出来就是悄悄漏掉。
    struct SkippedFolder: Codable, Equatable, Sendable {
        enum Reason: String, Codable, Sendable {
            /// 列不出来（权限、I/O）。
            case unreadable
            /// 链接进来的文件夹（符号链接）：不跟进去（可能指到任何地方，里面的照片移废片、写 XMP 会碰到场次外的文件）。
            case link
            /// 链接指的位置打不开（盘没挂上、目标删了）。
            case brokenLink = "broken_link"
        }
        /// 相对拍摄文件夹的路径。
        let path: String
        let reason: Reason

        var text: String {
            switch reason {
            case .unreadable: return "\(path)（读不了，看一下权限）"
            case .link: return "\(path)（是链接过来的文件夹，不跟进去）"
            case .brokenLink: return "\(path)（链接指的位置打不开）"
            }
        }

        /// 状态栏、分析结束那句用（没有 = nil）。
        static func note(_ folders: [SkippedFolder]) -> String? {
            guard !folders.isEmpty else { return nil }
            let list = FailureNames.list(folders.map(\.text), unit: "个")
            return "\(folders.count) 个子文件夹没读、里面的照片没算进来: " + list
                + " —— 要算进来的话把真的文件夹放进这个拍摄文件夹（或单独打开它）再分析"
        }
    }

    /// 照片文件夹的顶层列得出来吗（审查 D03）：列得出来 = nil；列不出来 = 给人看的话 —— 被系统隐私权限（桌面、文稿、下载、
    /// 外接盘、网络盘，点过「不允许」）拦下时点名系统设置里的开关，不再落到「没有支持的图片文件」。
    /// 只在分析开始前调（AnalysisEngine）：别放进最近场次、切场次那几条路 —— 读目录内容会让系统弹隐私询问，
    /// 最近菜单一刷就是 15 个框（README「别让系统意外弹隐私框」）。
    static func folderReadProblem(_ directory: URL) -> String? {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            return nil
        } catch {
            return Diagnostics.folderUnreadableMessage(directory, error: error)
        }
    }

    /// Recursive: wedding shoots routinely arrive as 仪式/晚宴/花絮 subfolders.
    /// RAW+JPEG pairing happens per-directory — same stem in different folders is
    /// two different shots, not a pair.
    /// previous：上一次分析给每张照片起的 id（AnalysisEngine 从旧 manifest 建，见 PhotoIDMemory.swift）——
    /// 认得出来的照片沿用旧 id，只给新来的起名。
    static func listPhotos(in directory: URL, previous: PreviousIDs = PreviousIDs()) -> [PhotoFile] {
        scan(in: directory, previous: previous).photos
    }

    /// listPhotos 外加没读进来的子文件夹（SkippedFolder）：分析结果要带回去、说清楚。
    static func scan(in directory: URL, previous: PreviousIDs = PreviousIDs()) -> (photos: [PhotoFile], skipped: [SkippedFolder]) {
        let fm = FileManager.default
        var images: [URL] = []
        var skipped: [SkippedFolder] = []
        let relative = PathRelativizer(roots: [directory.path])
        func skip(_ url: URL, _ reason: SkippedFolder.Reason) {
            let folder = SkippedFolder(path: relative.relative(url.path) ?? url.lastPathComponent, reason: reason)
            if !skipped.contains(where: { $0.path == folder.path }) { skipped.append(folder) }
        }
        // 不用 .skipsHiddenFiles：它也会跳过带「隐藏」标记的文件 —— FAT 卡上的隐藏属性（尼康等的「隐藏图像」）
        // 就是这个标记，那些是真照片；直接打开卡、或者访达拷出来的文件夹（标记会跟着拷）里它们被悄悄跳过，
        // 网格里没有、也不算「无法解析」。和存储卡导入一样，只跳过名字以点开头的（._ 文件、.Trashes）。
        // 读不了的子文件夹（权限、I/O）跳过、接着往下列（和以前一样）：一个子文件夹不该让整场分析失败。跳过的带回去说清楚。
        let skipUnreadable: (URL, Error) -> Bool = { url, error in
            AppLog.warning("analysis", "列照片时跳过读不了的 \(url.path)：\(Diagnostics.describeIO(error))")
            skip(url, .unreadable)
            return true
        }
        if let enumerator = fm.enumerator(at: directory,
                                          includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
                                          options: [.skipsPackageDescendants], errorHandler: skipUnreadable) {
            for case let url as URL in enumerator {
                if url.lastPathComponent.hasPrefix(".") {
                    if url.hasDirectoryPath { enumerator.skipDescendants() }
                    continue
                }
                if url.hasDirectoryPath, excludedSubfolders.contains(url.lastPathComponent) {
                    enumerator.skipDescendants()
                    continue
                }
                // 链接进来的文件夹枚举器不跟进去，以前一声不响；指到本场里面的不用说（那些照片按真实位置列过了）。
                if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: url.path, isDirectory: &isDir) {
                        if isDir.boolValue {
                            let target = url.resolvingSymlinksInPath().standardizedFileURL.path
                            let root = directory.resolvingSymlinksInPath().standardizedFileURL.path
                            if !excludedSubfolders.contains(url.lastPathComponent), target != root,
                               !target.hasPrefix(root + "/") {
                                skip(url, .link)
                            }
                            continue
                        }
                    } else if url.pathExtension.isEmpty {
                        skip(url, .brokenLink)
                        continue
                    }
                }
                // 名字像照片的文件夹（「客户挑的.jpg」）不是照片：以前被当成一张、报解析失败（EC-06）。里面的照片照常往下列。
                if imageExtensions.contains(url.pathExtension.lowercased()), !Self.isDirectory(url) {
                    images.append(url)
                }
            }
        }

        // Same-stem collisions WITHIN a kind (IMG_0001.HEIC + IMG_0001.JPG, or a
        // stray DNG beside its RAF) are NOT pairs — only RAW+one-JPEG pairs are.
        // Extras become standalone photos with the extension folded into the id;
        // letting the dictionary overwrite would silently drop a photo.
        var rawByKey: [String: URL] = [:]
        var jpegByKey: [String: URL] = [:]
        var extras: [URL] = []
        for url in images.sorted(by: { $0.path < $1.path }) {
            let key = url.deletingPathExtension().path
            if rawExtensions.contains(url.pathExtension.lowercased()) {
                if rawByKey[key] == nil { rawByKey[key] = url } else { extras.append(url) }
            } else {
                if jpegByKey[key] == nil { jpegByKey[key] = url } else { extras.append(url) }
            }
        }

        let keys = Set(rawByKey.keys).union(jpegByKey.keys).sorted()
        var stemCounts: [String: Int] = [:]
        for key in keys {
            stemCounts[URL(fileURLWithPath: key).lastPathComponent, default: 0] += 1
        }

        // Ids must be unique: they name previews/<id>.jpg and key every result
        // JSON. Prefixing only ONE parent level collided across scene folders
        // (仪式/JPG/DSC_0001 vs 晚宴/JPG/DSC_0001 → both "JPG_DSC_0001"), which
        // dropped a photo from the manifest and had two workers writing the same
        // preview file. Colliding stems now carry their whole path below the
        // shoot root; unique ones keep the bare stem so existing sessions still
        // match on incremental re-analysis.
        // Compare path COMPONENTS with symlinks resolved on both sides: a plain
        // string prefix test fails whenever the shoot lives under a symlinked
        // parent (/tmp → /private/tmp is the everyday case) and would bake the
        // whole absolute path into the id.
        let rootParts = directory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        func pathScopedID(_ fileURL: URL) -> String {
            let fileParts = fileURL.resolvingSymlinksInPath().standardizedFileURL
                .deletingPathExtension().pathComponents
            let parts: [String]
            if fileParts.count > rootParts.count,
               Array(fileParts.prefix(rootParts.count)) == rootParts {
                parts = Array(fileParts.dropFirst(rootParts.count))
            } else {
                // 兜底：拿不到相对路径也只取最后几级，别把整条绝对路径写进文件名
                parts = Array(fileParts.suffix(3))
            }
            return parts.isEmpty ? fileURL.deletingPathExtension().lastPathComponent
                                 : parts.joined(separator: "_")
        }
        var usedIDs = Set<String>()
        func claim(_ candidate: String) -> String {
            var id = candidate
            var n = 2
            while usedIDs.contains(id) {
                id = "\(candidate)_\(n)"
                n += 1
            }
            usedIDs.insert(id)
            return id
        }

        // 第一遍：上一次分析过的照片沿用上一次的 id（按相对拍摄根目录的路径认），先全部占进 usedIDs，
        // 第二遍再给新来的起名。撞名状态变了（后加了同名子文件夹、移走了同名的一张）没动过的照片 id 也不变；
        // 根目录新来的同名文件算出来的裸 stem 也抢不走旧 id（它拿 _2）。
        let kept = previous.match(pairs: keys.map { [jpegByKey[$0], rawByKey[$0]].compactMap { $0 } },
                                  extras: extras, root: directory)
        for id in kept.pairs + kept.extras { if let id { usedIDs.insert(id) } }

        let paired = keys.enumerated().map { i, key -> PhotoFile in
            let keyURL = URL(fileURLWithPath: key)
            let bareStem = keyURL.lastPathComponent
            let candidate = stemCounts[bareStem]! > 1 ? pathScopedID(keyURL) : bareStem
            let raw = rawByKey[key]
            let jpeg = jpegByKey[key]
            let stem = kept.pairs[i] ?? claim(candidate)
            return PhotoFile(stem: stem, primaryURL: raw ?? jpeg!, decodeURL: jpeg ?? raw!,
                             refound: kept.refound.contains(stem))
        }
        let extraFiles = extras.enumerated().map { j, url -> PhotoFile in
            if let old = kept.extras[j] {
                return PhotoFile(stem: old, primaryURL: url, decodeURL: url, refound: kept.refound.contains(old))
            }
            let ext = url.pathExtension.lowercased()
            let bare = "\(url.deletingPathExtension().lastPathComponent)_\(ext)"
            // Only reach for the path-scoped form when the cheap one is taken —
            // keeps ids stable for the common no-collision case.
            let candidate = usedIDs.contains(bare) ? "\(pathScopedID(url))_\(ext)" : bare
            return PhotoFile(stem: claim(candidate), primaryURL: url, decodeURL: url)
        }
        return (paired + extraFiles, skipped.sorted { $0.path < $1.path })
    }

    /// 枚举器给的 URL 是不是文件夹：只对扩展名像照片的那几个问（预取过 isDirectoryKey，不另外 stat）。
    /// 指向文件夹的符号链接不算（和以前一样当一张、解不开报失败；枚举器本来就不跟进去）。
    private static func isDirectory(_ url: URL) -> Bool {
        if url.hasDirectoryPath { return true }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    static func load(_ url: URL) -> Loaded? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: analysisMaxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }

        var captureTime: Date?
        var captureSubsec = 0.0
        var cameraModel: String?
        var bodySerial: String?
        var shutterSec: Double?
        var aperture: Double?
        var iso: Int?
        var focal35: Int?
        var lensModel: String?
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                // DateTimeOriginal first; scans/screenshots/some HEIC only carry
                // Digitized or the TIFF DateTime — better than undated, which
                // drops the photo out of chapters and time ordering entirely.
                let candidates: [String?] = [
                    exif[kCGImagePropertyExifDateTimeOriginal] as? String,
                    exif[kCGImagePropertyExifDateTimeDigitized] as? String,
                    tiff?[kCGImagePropertyTIFFDateTime] as? String,
                ]
                for case let dateString? in candidates {
                    if let date = Self.exifDateFormatter.date(from: dateString) {
                        captureTime = date
                        break
                    }
                }
                if let sub = exif[kCGImagePropertyExifSubsecTimeOriginal] as? String,
                   let digits = Double("0." + sub.trimmingCharacters(in: .whitespaces)) {
                    captureSubsec = digits
                }
                // 只收有限正数（ExifValues.swift）：0/1 的快门进了 manifest，显示参数时 1/0 会崩；
                // 非有限值进 JSONSerialization 会抛 NSException。
                shutterSec = Self.positiveFinite(exif[kCGImagePropertyExifExposureTime] as? Double)
                aperture = Self.positiveFinite(exif[kCGImagePropertyExifFNumber] as? Double)
                iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first
                focal35 = Self.positiveInt(exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int)
                if focal35 == nil {
                    // fallback: raw focal length, close enough for the warning
                    focal35 = Self.focalMillimeters(exif[kCGImagePropertyExifFocalLength] as? Double)
                }
                lensModel = exif[kCGImagePropertyExifLensModel] as? String
            }
            cameraModel = tiff?[kCGImagePropertyTIFFModel] as? String
            bodySerial = Self.bodySerial(in: props)
        }

        let display = SharpRenderer.retagged(image, as: CameraColor.assumed(url: url, source: source))
        return Loaded(image: image, display: display, captureTime: captureTime, captureSubsec: captureSubsec,
                      cameraModel: cameraModel, bodySerial: bodySerial,
                      shutterSec: shutterSec, aperture: aperture, iso: iso,
                      focal35: focal35, lensModel: lensModel)
    }

    /// 机身序列号：先看 EXIF 的 BodySerialNumber（富士、索尼、新的佳能尼康都写这里），老机型写在
    /// ExifAux 或厂商自己的段里。都没有 = nil（手机、扫描件），这时只能按型号认机身。
    static func bodySerial(in props: [CFString: Any]) -> String? {
        func dict(_ key: CFString) -> [CFString: Any]? { props[key] as? [CFString: Any] }
        let candidates: [Any?] = [
            dict(kCGImagePropertyExifDictionary)?[kCGImagePropertyExifBodySerialNumber],
            dict(kCGImagePropertyExifAuxDictionary)?[kCGImagePropertyExifAuxSerialNumber],
            dict(kCGImagePropertyMakerCanonDictionary)?[kCGImagePropertyMakerCanonCameraSerialNumber],
            dict(kCGImagePropertyMakerNikonDictionary)?[kCGImagePropertyMakerNikonCameraSerialNumber],
        ]
        for case let value? in candidates {
            let text = (value as? String) ?? (value as? NSNumber)?.stringValue ?? ""
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// 只读文件头拿序列号（不解码，一张一两毫秒）：给这一版之前分析的场次补机身身份。
    /// 文件读不了 = nil（下次再补）；读得了、没写序列号 = ""（记下来，别每次都读）。
    static func bodySerial(of url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        return bodySerial(in: props) ?? ""
    }

    /// 文件不完整（读卡出错、拷贝中断、网盘只同步了一半）：ImageIO 照样解得开，缺的那截补灰 / 补黑，判决就按假画面走。
    /// JPEG、PNG、HEIF 各按自己的结束结构看；别的格式不查。
    static func fileTruncated(_ url: URL) -> Bool {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return jpegTruncated(url)
        case "png": return pngTruncated(url)
        case "heic", "heif", "hif", "avif": return heifTruncated(url)
        default: return false
        }
    }

    /// PNG 按块走：8 字节签名，之后每块 4 字节长度 + 4 字节类型 + 数据 + 4 字节 CRC。走到 IEND 就是完整的
    /// （IEND 后面接什么都不管）；一块超出文件、走到文件尾也没见到 IEND = 截断。签名不对的不算（别冤枉好片）。
    static func pngTruncated(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return false }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            guard n > 8, (0..<8).allSatisfy({ b[$0] == signature[$0] }) else { return false }
            var i = 8
            while i + 8 <= n {
                let length = (0..<4).reduce(0) { $0 << 8 | Int(b[i + $1]) }
                if b[i + 4] == 0x49, b[i + 5] == 0x45, b[i + 6] == 0x4E, b[i + 7] == 0x44 { return false }  // IEND
                i += 12 + length
            }
            return true
        }
    }

    /// HEIF（HEIC / HIF / AVIF）按最外层的盒子走：4 字节长度 + 4 字节类型（长度 1 = 后面跟 8 字节的长度，0 = 到文件尾）。
    /// meta / mdat / moov 这几个主体盒子超出文件 = 截断；别的盒子超出、而 meta 和 mdat 都已经完整的，当尾随数据
    /// （有的相机 / 手机在图后面接别的东西）。开头不是 ftyp 的不算。
    static func heifTruncated(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return false }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            func number(_ at: Int, _ count: Int) -> UInt64 {
                (0..<count).reduce(UInt64(0)) { $0 << 8 | UInt64(b[at + $1]) }
            }
            func type(_ at: Int) -> String { String(decoding: (at..<(at + 4)).map { b[$0] }, as: UTF8.self) }
            guard n >= 12, type(4) == "ftyp" else { return false }
            var i = 0
            var seen = Set<String>()
            while i + 8 <= n {
                var size = number(i, 4)
                let name = type(i + 4)
                var header: UInt64 = 8
                if size == 1 {
                    guard i + 16 <= n else { return !(seen.contains("meta") && seen.contains("mdat")) }
                    size = number(i + 8, 8)
                    header = 16
                } else if size == 0 {
                    return false
                }
                if size < header { return false }  // 不是盒子结构了
                if size > UInt64(n - i) {
                    if ["meta", "mdat", "moov"].contains(name) { return true }
                    return !(seen.contains("meta") && seen.contains("mdat"))
                }
                seen.insert(name)
                i += Int(size)
            }
            // 尾巴上剩半个盒子头、图的数据还一点没见着：也是截断。
            return i < n && seen.contains("meta") && !seen.contains("mdat") && !seen.contains("moov")
        }
    }

    /// JPEG 尾巴被截掉了（读卡出错、拷贝中断、网盘只同步了一半）：ImageIO 把缺的部分补成灰照样解码，
    /// CGImageSourceGetStatus 也说 complete，只能自己看文件结束标记 EOI (FF D9)。
    /// 先看最后 64KB（正常 JPEG 的 EOI 后面最多跟些填充 / 厂商尾巴）；没有的话从头按段走一遍，
    /// 找主图自己的 EOI —— 动态照片（Pixel / 三星）在 EOI 后面接了整段视频，尾巴里本来就没有 FF D9。
    /// 不是 JPEG、或者结构看不懂的，都不算截断（解码已经成功了，别冤枉好片）。
    static func jpegTruncated(_ url: URL) -> Bool {
        guard ["jpg", "jpeg"].contains(url.pathExtension.lowercased()),
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 4 else { return false }
        try? handle.seek(toOffset: size > 65536 ? size - 65536 : 0)
        guard let tail = try? handle.readToEnd() else { return false }
        if tail.range(of: Data([0xFF, 0xD9])) != nil { return false }
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return false }
        return !jpegHasEOI(data)
    }

    /// 按 JPEG 段结构走到主图的 EOI：段头带长度的直接跳；SOS 之后是熵编码数据，
    /// 里面的 FF 后面跟 00（填充）或 D0–D7（RST）都不是段标记。走到文件尾还没见到 EOI = 截断。
    /// 看不懂的结构返回 true（当作完整）。
    private static func jpegHasEOI(_ data: Data) -> Bool {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            guard n > 4, b[0] == 0xFF, b[1] == 0xD8 else { return true }
            let rst: ClosedRange<UInt8> = 0xD0...0xD7
            var i = 2
            while i + 1 < n {
                guard b[i] == 0xFF else { return true }
                let marker = b[i + 1]
                if marker == 0xD9 { return true }
                if marker == 0xFF {
                    i += 1
                    continue
                }
                if marker == 0x01 || rst.contains(marker) {
                    i += 2
                    continue
                }
                guard i + 3 < n else { return false }
                i += 2 + (Int(b[i + 2]) << 8 | Int(b[i + 3]))
                guard marker == 0xDA else { continue }
                // 熵编码数据：找下一个真正的段标记（FF 后面不是 00、也不是 RST）。
                while i + 1 < n {
                    let next = b[i + 1]
                    if b[i] == 0xFF, next != 0x00, !rst.contains(next) { break }
                    i += 1
                }
            }
            return false
        }
    }

    static let exifDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        f.timeZone = TimeZone.current
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Downscale an already-decoded analysis image to preview size and save as JPEG.
    static func savePreview(_ image: CGImage, to url: URL) -> Bool {
        let scale = Double(previewMaxPixel) / Double(max(image.width, image.height))
        let w = min(image.width, Int(Double(image.width) * scale))
        let h = min(image.height, Int(Double(image.height) * scale))

        guard let context = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return false }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let scaled = context.makeImage() else { return false }

        // Write beside the target and rename: a crash mid-write used to leave a
        // truncated preview that the reuse check ("file exists") trusted forever.
        // 临时名只用 UUID，不从目标名派生（审查 EC-06）：以前是「. + 目标名 + . + 8 位 + .tmp」，比 <id>.jpg 长 14 个字符，
        // ImageIO 的 CGImageDestinationCreateWithURL 不收 ≥ 250 个字符的文件名 —— 主干 ≥ 232 个字符的照片预览写不出来、
        // 整张算分析失败，还报成「文件损坏」。现在目标名能到文件系统的上限（255）。
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".preview-\(UUID().uuidString).tmp")
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, scaled, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
    }

    /// Extract an 8-bit RGBA pixel buffer (4 bytes/px, alpha ignored) from a
    /// CGImage. One buffer feeds exposure clipping, grayscale conversion, and
    /// pHash — the metrics read stride-4 directly, so no repack pass (which was
    /// a full extra ~28MB copy per photo) is needed.
    static func rgbaBuffer(_ image: CGImage) -> (pixels: [UInt8], width: Int, height: Int)? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        // The context must be created AND drawn inside the pointer's scope — an
        // inout `&rgba` handed to CGContext only stays valid for that one call.
        let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? (rgba, w, h) : nil
    }
}
