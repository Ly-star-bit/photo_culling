import Foundation

/// 照片 id 要稳：overrides、accepted、client_picks、xmp_state、layer2、appeal、previews/<id>.jpg、拼图托盘全按 id 记，
/// 没有任何改名迁移。listPhotos 以前只看「这一次」有没有撞名来起名：后加了同名子文件夹、或者移走了同名的一张以后，
/// 没动过的照片 id 跟着变（DSCF0001 ↔ 主机位_DSCF0001），人工改判、客户选中、XMP 记录全对不上，还整张重分析；
/// 根目录新来的同名文件算出来正好是裸 stem，会顶替原来那张的 id，继承它的改判、盖掉它的预览图。
/// 现在上一次分析过的照片按「相对拍摄根目录的路径」沿用上一次的 id（listPhotos 第一遍先全部占上），只给新来的起名。
/// 老场次第一次跑就是原样留着 manifest 里的 id，判决尺度、XMP 都不动。
extension ImageLoader {
    struct PreviousIDs {
        /// 相对路径（各级用 / 连，带扩展名）→ 旧 id。raw_path、decode_path 各记一条：RAW 后补进来（主文件从 JPG
        /// 换成 RAF）、JPG 删掉只剩 RAW，都还认得。
        private var byFile: [String: String] = [:]
        /// 相对路径去掉扩展名 → 这个位置上的旧 id。文件整个换了格式（JPG 换成 HEIC）时的退路，只剩一个没人要的才用。
        private var byKey: [String: Set<String>] = [:]
        /// 旧 id → 上一次分析时解码那个文件的大小 + 修改时间（layer1 的 src_size / src_mtime）：改名认回 id 的第三遍用（EC-02）。
        /// 只有上一次分析成了的（manifest 的 photos 里有、layer1 记了大小的）才有；老结果没记 src_size 的不认（只凭修改时间太弱）。
        private var fingerprints: [String: FileStamp] = [:]
        /// 旧 id → 分析时那张照片的样子：同一个 id 上换了别的照片靠它认（replaced）。
        private(set) var shots: [String: Shot] = [:]
        /// 旧 id → 那一行的 raw_path、decode_path（要记进 photos_gone 时用）。
        private var paths: [String: (raw: String, decode: String)] = [:]

        var isEmpty: Bool { byFile.isEmpty }

        /// 分析时解码那个文件：相对拍摄根目录的路径、大小、EXIF 拍摄时间（manifest 的 capture_time 写法）。
        struct Shot: Equatable {
            let rel: String?
            let size: Int
            let captureTime: String
        }

        /// manifest.json 里又一列：以前列过、后来不在文件夹里了、但这一场还记着它的改判 / 客户选中等的照片。以后同名的新文件
        /// 认走这个 id 时（隔了一批才轮到同一个编号）照样能核对是不是同一张。
        static let goneKey = "photos_gone"

        init() {}

        /// manifest.json 里和 photos 并列的一份：上一次列出来、却没进 photos 的照片（取消时还没轮到的、这一次解码失败的），
        /// 只记 id、raw_path、decode_path。只靠 photos 的话，沿用下来的 id 掉出去一次，下一次就按撞名规矩重新起名
        /// （仪式_DSC_0001 又变回 DSC_0001）。每次分析只写这一次列出来的，不和更早的合并：移走了的照片照旧放掉它的 id。
        static let idOnlyKey = "photos_without_results"

        /// 从上一次的 manifest 建表 —— 不管哪个引擎、哪个分析版本写的：版本升级整场重分析时 id 也得沿用。
        /// 路径先相对旧 manifest 的 photo_dir 算（拍摄文件夹挪过、外置盘换了挂载点也对得上），套不上再相对这一次的根目录。
        /// photos 先、idOnlyKey 那份后（同一个文件先记下的算）。
        /// layer1：上一次的 layer1_results.json（按字典读的），只拿每张的 src_size / src_mtime 当指纹 —— 不管哪个分析版本写的
        /// （文件大小、修改时间和分析口径无关，版本升级整场重分析时改了名的照片也认得回来）。
        init(manifest: [String: Any]?, layer1: [String: Any]? = nil, photoDir: URL) {
            let analyzed = JSONRows.objects(manifest?["photos"]) ?? []
            let idOnly = JSONRows.objects(manifest?[Self.idOnlyKey]) ?? []
            let gone = JSONRows.objects(manifest?[Self.goneKey]) ?? []
            let rows = analyzed + idOnly
            guard !rows.isEmpty || !gone.isEmpty else { return }
            let analyzedIDs = Set(analyzed.compactMap { $0["id"] as? String })
            for r in JSONRows.objects(layer1?["results"]) ?? [] {
                guard let id = r["id"] as? String, analyzedIDs.contains(id),
                      let size = r["src_size"] as? Int, size > 0,
                      let mtime = r["src_mtime"] as? Double, mtime.isFinite else { continue }
                fingerprints[id] = FileStamp(size: size, mtime: mtime)
            }
            var roots: [String] = []
            if let old = manifest?["photo_dir"] as? String, !old.isEmpty { roots.append(old) }
            roots.append(photoDir.path)
            let relativizer = PathRelativizer(roots: roots)
            // photos 的大小在 layer1（上面的指纹），photos_without_results、photos_gone 自己带着；先记下的算。
            for row in rows + gone {
                guard let id = row["id"] as? String, !id.isEmpty, shots[id] == nil,
                      let time = row["capture_time"] as? String,
                      let decode = (row["decode_path"] as? String) ?? (row["raw_path"] as? String),
                      let size = fingerprints[id]?.size ?? (row["src_size"] as? Int), size > 0 else { continue }
                shots[id] = Shot(rel: relativizer.relative(decode), size: size, captureTime: time)
                paths[id] = ((row["raw_path"] as? String) ?? decode, decode)
            }
            for row in rows {
                guard let id = row["id"] as? String, !id.isEmpty else { continue }
                for field in ["raw_path", "decode_path"] {
                    guard let path = row[field] as? String, !path.isEmpty,
                          let rel = relativizer.relative(path) else { continue }
                    if byFile[rel] == nil { byFile[rel] = id }
                    byKey[PathRelativizer.dropExtension(rel), default: []].insert(id)
                }
            }
        }

        /// 拍摄时间**和**大小都和分析时不一样，才算换成了别的照片。只是大小变了（修图软件原地存回、往 JPEG 里写星级）
        /// 还是同一张；现在读不到拍摄时间的沿用旧记录。
        static func isReplaced(_ shot: Shot, size: Int, captureTime: String?) -> Bool {
            // 「0000:00:00」、一串空格这种占位的日期当读不到（有的修图软件存回时这么写）。
            guard size != shot.size, let captureTime, captureTime.hasPrefix("19") || captureTime.hasPrefix("20")
            else { return false }
            return captureTime != shot.captureTime
        }

        /// 同一个 id 上换了别的照片的那些（固定的工作文件夹反复用、相机编号归零）：它们的改判、客户选中、备注不能沿用。
        /// 只给大小变了的读文件头。
        func replaced(_ photos: [PhotoFile], root: URL) -> Set<String> {
            guard !shots.isEmpty else { return [] }
            let relativizer = PathRelativizer(roots: [root.path])
            var out = Set<String>()
            for file in photos {
                guard let shot = shots[file.stem] else { continue }
                // 上一次解码的那个文件还在这一张里就比它；不在了（JPG 删了、换了格式）比现在解码用的那个。
                let url = [file.decodeURL, file.primaryURL].first { shot.rel != nil && relativizer.relative($0.path) == shot.rel }
                    ?? file.decodeURL
                guard let stamp = FileStamp.of(url), stamp.size != shot.size else { continue }
                // 这个文件头读不出来（0 字节的 JPG）就看同一张的 RAW。
                let time = SessionLocation.exifCaptureTime(url) ?? SessionLocation.exifCaptureTime(file.primaryURL)
                if Self.isReplaced(shot, size: stamp.size, captureTime: time) { out.insert(file.stem) }
            }
            return out
        }

        /// 这一次 manifest 要带着的 photos_gone：以前记过样子、这一次文件夹里没有（`current`）、而这一场还记着它
        /// 什么（`recorded`）的那几张。
        func goneRows(current: Set<String>, recorded: Set<String>) -> [[String: Any]] {
            shots.keys.filter { !current.contains($0) && recorded.contains($0) }.sorted().compactMap { id in
                guard let shot = shots[id], let path = paths[id] else { return nil }
                return ["id": id, "raw_path": path.raw, "decode_path": path.decode,
                        "src_size": shot.size, "capture_time": shot.captureTime]
            }
        }

        /// 第一遍：给这一次的照片找上一次的 id。pairs[i] 是第 i 张配对照片的文件（解码用的 JPG 在前、RAW 在后），
        /// extras 是同一个文件夹里同名同类多出来的单张（IMG_0001.HEIC 旁边的 IMG_0001.JPG）。一个旧 id 只给一张：
        /// 先按文件认（配对的先、多出来的后），都认不出来的配对照片再按去掉扩展名的位置认（只剩一个没人要的旧 id 才算）。
        /// 认不出来的 = nil，listPhotos 第二遍照老规矩起名。
        /// 前两遍都没认出来的，第三遍按指纹认（fingerprintMatches）；refound 是这一遍认回来的旧 id。`stamp` 只给自检换掉。
        func match(pairs: [[URL]], extras: [URL], root: URL,
                   stamp: (URL) -> FileStamp? = FileStamp.of) -> (pairs: [String?], extras: [String?], refound: Set<String>) {
            var pairIDs = [String?](repeating: nil, count: pairs.count)
            var extraIDs = [String?](repeating: nil, count: extras.count)
            guard !byFile.isEmpty else { return (pairIDs, extraIDs, []) }
            let relativizer = PathRelativizer(roots: [root.path])
            var taken = Set<String>()
            func take(_ rel: String?) -> String? {
                guard let rel, let id = byFile[rel], !taken.contains(id) else { return nil }
                taken.insert(id)
                return id
            }
            let pairRels = pairs.map { files in files.map { relativizer.relative($0.path) } }
            for i in pairs.indices {
                for rel in pairRels[i] {
                    if let id = take(rel) { pairIDs[i] = id; break }
                }
            }
            for (j, url) in extras.enumerated() {
                extraIDs[j] = take(relativizer.relative(url.path))
            }
            for i in pairs.indices where pairIDs[i] == nil {
                guard let rel = pairRels[i].compactMap({ $0 }).first else { continue }
                let free = (byKey[PathRelativizer.dropExtension(rel)] ?? []).subtracting(taken)
                guard free.count == 1, let id = free.first else { continue }
                taken.insert(id)
                pairIDs[i] = id
            }

            // 第三遍（审查 EC-02）：分析过以后在访达 / Bridge 里改了名（或挪到别的子文件夹）的照片，以前当新照片重新分析，
            // 人工改判、客户选中挂在旧 id 上静默丢掉。改名不动文件大小和修改时间：前两遍都没认出来的新文件，拿它和
            // 「上一次分析过、这一次路径已经不在」（前两遍没人要）的旧 id 比指纹，对上就沿用旧 id —— 改判、客户选中、客户备注、
            // XMP 记录、拼图都按 id 记，跟着回来；分析结果（同一个 id、同样的大小和修改时间）原样复用，预览图也还是那张。
            // 复制一份、原件还在的：原件第一遍按路径拿走了旧 id，副本没得对。对不上、对上几个的照旧当新照片（fingerprintMatches）。
            let oldLeft = fingerprints.filter { !taken.contains($0.key) }
            guard !oldLeft.isEmpty else { return (pairIDs, extraIDs, []) }
            // 新文件：没认出来的配对照片（解码用的那个文件在前，指纹就是它的）、多出来的单张。只 stat 这几个。
            var candidates: [(pair: Int?, extra: Int?, url: URL)] = []
            for i in pairs.indices where pairIDs[i] == nil {
                if let url = pairs[i].first { candidates.append((i, nil, url)) }
            }
            for j in extras.indices where extraIDs[j] == nil { candidates.append((nil, j, extras[j])) }
            guard !candidates.isEmpty else { return (pairIDs, extraIDs, []) }
            let found = Self.fingerprintMatches(new: candidates.map { stamp($0.url) }, old: oldLeft,
                                                claimed: fingerprints.filter { taken.contains($0.key) })
            var refound = Set<String>()
            for (k, id) in found {
                if let i = candidates[k].pair { pairIDs[i] = id }
                if let j = candidates[k].extra { extraIDs[j] = id }
                refound.insert(id)
            }
            return (pairIDs, extraIDs, refound)
        }

        /// 新文件的指纹（nil = stat 不出来）对旧 id 的指纹：大小一样、修改时间差不到 1 秒（和分析复用同一个口径）算对上。
        /// 只认一对一 —— 这个新文件只对上这一个旧 id，这个旧 id 也只被这一个新文件对上；同一秒连拍的无损 RAW 大小一样、
        /// 修改时间也一样，对上几个的不猜。`claimed` = 前两遍按路径已经认走的旧 id 的指纹：新文件和其中哪个也对得上，
        /// 一样不猜（发版前审查：连拍 X、Y 同大小同一秒，在访达里删了 Y、把 X 复制进子文件夹 —— X 按路径认走自己的 id，
        /// 副本只剩 Y 可对，以前就把 Y 的判决、客户选中、预览图安到了 X 的副本上）。返回 新文件下标 → 旧 id。
        /// 纯函数（--session-input-selftest 直接测）。
        static func fingerprintMatches(new: [FileStamp?], old: [String: FileStamp],
                                       claimed: [String: FileStamp] = [:]) -> [Int: String] {
            var bySize: [Int: [(id: String, mtime: Double)]] = [:]
            for (id, s) in old { bySize[s.size, default: []].append((id, s.mtime)) }
            var claimedBySize: [Int: [Double]] = [:]
            for (_, s) in claimed { claimedBySize[s.size, default: []].append(s.mtime) }
            var hits: [Int: [String]] = [:]
            var claims: [String: Int] = [:]
            for (k, s) in new.enumerated() {
                guard let s, s.size > 0 else { continue }
                if (claimedBySize[s.size] ?? []).contains(where: { abs($0 - s.mtime) < 1.0 }) { continue }
                let ids = (bySize[s.size] ?? []).filter { abs($0.mtime - s.mtime) < 1.0 }.map(\.id)
                guard !ids.isEmpty else { continue }
                hits[k] = ids
                for id in ids { claims[id, default: 0] += 1 }
            }
            var out: [Int: String] = [:]
            for (k, ids) in hits where ids.count == 1 && claims[ids[0]] == 1 { out[k] = ids[0] }
            return out
        }
    }

    /// 文件路径 → 相对拍摄根目录的路径（各级用 / 连）。按路径的各级比，不按字符串前缀；先比原样的写法，
    /// 套不上再比解析过符号链接的（枚举器给的路径和传进来的根目录写法不一样、拍摄文件夹在符号链接底下）。
    /// /private/tmp、/private/var 当成 /tmp、/var：macOS 上同一个地方的两种写法，不用碰磁盘就对得上。
    struct PathRelativizer {
        private let plainRoots: [[String]]
        private let resolvedRoots: [[String]]

        init(roots: [String]) {
            let urls = roots.map { URL(fileURLWithPath: $0) }
            plainRoots = urls.map { Self.folded($0.standardizedFileURL.pathComponents) }
            resolvedRoots = urls.map { Self.folded($0.resolvingSymlinksInPath().standardizedFileURL.pathComponents) }
        }

        func relative(_ path: String) -> String? {
            let url = URL(fileURLWithPath: path)
            let plain = Self.folded(url.standardizedFileURL.pathComponents)
            if let rel = Self.strip(plain, roots: plainRoots) ?? Self.strip(plain, roots: resolvedRoots) {
                return rel
            }
            let resolved = Self.folded(url.resolvingSymlinksInPath().standardizedFileURL.pathComponents)
            return Self.strip(resolved, roots: resolvedRoots) ?? Self.strip(resolved, roots: plainRoots)
        }

        static func dropExtension(_ rel: String) -> String {
            (rel as NSString).deletingPathExtension
        }

        private static func strip(_ parts: [String], roots: [[String]]) -> String? {
            for root in roots where parts.count > root.count {
                guard Array(parts.prefix(root.count)) == root else { continue }
                return parts.dropFirst(root.count).joined(separator: "/")
            }
            return nil
        }

        private static func folded(_ parts: [String]) -> [String] {
            let aliased: Set<String> = ["tmp", "var", "etc"]
            guard parts.count >= 3, parts[0] == "/", parts[1] == "private", aliased.contains(parts[2]) else { return parts }
            var out = parts
            out.remove(at: 1)
            return out
        }
    }
}
