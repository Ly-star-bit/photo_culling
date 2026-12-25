import Foundation
import Darwin

// MARK: - 交付对照：导出的文件名 → 照片 id / 原片（这一场的 exports.json）
//
// 导出 JPG、精华 Top N、水印页每导一次，记下「写出去的文件名 → 哪一张照片、原片在哪」，存在这一场的会话目录
// （exports.json，只留最近 30 次）。不写进导出文件夹：那个文件夹是整个发给客户的。
// 用处：客户按交付文件名回复（精华的 01_DSCF7207、水印页的 DSCF7207_wm、自定义模板的 20261021_017），
// 「导入客户选择」靠它认回原片（ClientReply 的 Lookup）；以后精修图对回原片也从这里起步。
// 只认本工具导出时记下的名字：在 Lightroom 里另外改名导出的、这一版以前导出的，照样对不上（列在「没认出」里，不猜）。

struct DeliveryRecord: Codable, Equatable {
    /// 哪个出口。存成字符串（`kind`），以后加出口旧版也读得了。
    enum Kind: String {
        case jpeg, highlights, watermark
    }

    struct File: Codable, Equatable {
        /// 写出去的文件名（带 .jpg；同名另存的 -2、-3 照实记）。
        var file: String
        /// 照片 id。
        var id: String
        /// 原片路径（RAW+JPG 一对记 RAW）。
        var original: String
    }

    /// 这次没写出去的一张（优化分析 EC-08：状态栏只列前 3 张，全名单在这里）。
    struct Failure: Codable, Equatable {
        /// 照片 id。
        var id: String
        /// 给人看的原因（盘满了、没有权限……；说不出来 = 空）。
        var reason: String
    }

    var id: String
    var at: Date
    /// jpeg = 导出 JPG，highlights = 精华 Top N，watermark = 水印页。
    var kind: String
    /// 导出到的文件夹。
    var folder: String
    /// 按导出顺序（精华按名次）。只有真写出去的；失败的不记在这里。
    var files: [File]
    /// 这次导出失败的那几张，按导出顺序（导出 JPG / 精华）；没有失败 = nil，不写这个键（老版本读得了，老记录读进来也是 nil）。
    /// 一张都没写出去的那次整条不记（见 recordDelivery），全名单在日志里。
    var failed: [Failure]?

    init(kind: Kind, folder: URL, files: [File], failed: [Failure] = [], at: Date = Date()) {
        id = UUID().uuidString
        self.at = at
        self.kind = kind.rawValue
        self.folder = folder.path
        self.files = files
        self.failed = failed.isEmpty ? nil : failed
    }
}

enum DeliveryLedger {
    static let fileName = "exports.json"
    /// 和确认表记录一样，只留最近 30 次。
    static let limit = 30

    /// 坏掉的单条跳过，别的照用。
    private struct Lenient: Decodable {
        let record: DeliveryRecord?
        init(from decoder: Decoder) throws { record = try? DeliveryRecord(from: decoder) }
    }

    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// 修改时间 + 大小：导入客户选择边打字边认，每敲一个字都要读一遍，没变就用上次解出来的。
    private struct Stamp: Equatable {
        let modified: Date?
        let size: Int?
    }

    @MainActor private static var cache: (path: String, stamp: Stamp, records: [DeliveryRecord])?

    private static func stamp(_ url: URL) -> Stamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return Stamp(modified: attrs[.modificationDate] as? Date, size: (attrs[.size] as? NSNumber)?.intValue)
    }

    /// 解出来的记录；nil = 整份不是记录的数组（坏了）。
    private static func decode(_ data: Data) -> [DeliveryRecord]? {
        (try? decoder().decode([Lenient].self, from: data)).map { $0.compactMap(\.record) }
    }

    /// 这一场的对照，最早的在前。没有 / 读不出 = 空。读不出来的不记进缓存：改回权限以后修改时间、大小都没变，
    /// 记了就一直是空的。
    @MainActor static func load(_ url: URL) -> [DeliveryRecord] {
        guard let now = stamp(url) else { return [] }
        if let cache, cache.path == url.path, cache.stamp == now { return cache.records }
        guard let data = try? Data(contentsOf: url) else { return [] }
        let records = decode(data) ?? []
        cache = (url.path, now, records)
        return records
    }

    /// 盘上的一条：解得开的记录，或者解不开的那一条原样（新版本改了字段、手改坏了一条）—— 写回去时原样留着，
    /// 不在下一次记一笔时悄悄丢掉（照 sessions.json 的 SessionsIndexFile.unknown）。
    private enum Entry {
        case record(DeliveryRecord)
        case raw(Data)
    }

    /// 一条一条解；nil = 整份不是数组（截断、零长度、手改坏了括号）。
    private static func entries(_ data: Data) -> [Entry]? {
        guard let array = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [Any] else {
            return nil
        }
        let d = decoder()
        return array.compactMap { element -> Entry? in
            // sortedKeys：同一条每次序列化出来一字不差。
            guard let raw = try? JSONSerialization.data(withJSONObject: element, options: [.fragmentsAllowed, .sortedKeys])
            else { return nil }
            if let record = try? d.decode(DeliveryRecord.self, from: raw) { return .record(record) }
            return .raw(raw)
        }
    }

    /// 记一笔的结果。
    enum AppendResult: Equatable {
        /// 写进去了。`movedCorrupt` = 原来那份整份解不开，原件挪到了哪（exports.corrupt-<时间>.json）。
        case written(movedCorrupt: URL?)
        /// 原件在、却读不出来（权限、I/O），或者解不开又挪不开：没写，原件原样留着（拿空的去盖就全没了）。关联值是原因。
        case refused(String)
        /// 写不进去（盘满了……）。关联值是原因。
        case writeFailed(String)
    }

    /// 记一次（只留最近 30 次）。和场次里别的小文件一样（SessionPersistence.swift，审查 S02）分清四种：没有 = 从空的开始；
    /// 解不开 = 先挪成 exports.corrupt-<时间>.json（同名已有加 -2，不盖掉上一次挪开的）再写；读不出来、挪不开 = 不写；
    /// 解得开的照用，其中解不开的单条原样写回去。
    @MainActor @discardableResult
    static func append(_ record: DeliveryRecord, to url: URL) -> AppendResult {
        var kept: [Entry] = []
        var moved: URL?
        if FileManager.default.fileExists(atPath: url.path) {
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                SessionFiles.log.error("读不出 \(url.path, privacy: .public)：\(error.localizedDescription, privacy: .public)")
                return .refused("读不出来（\(CardImporter.describe(error))）")
            }
            if let old = entries(data) {
                kept = old
            } else if let target = SessionFiles.moveAside(url) {
                moved = target
            } else {
                return .refused("解不开、也挪不开")
            }
        }
        let all = Array((kept + [.record(record)]).suffix(limit))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let records = all.compactMap { entry -> DeliveryRecord? in
            if case .record(let r) = entry { return r }
            return nil
        }
        let data: Data
        do {
            if records.count == all.count {
                data = try encoder.encode(records)
            } else {
                var out = Data("[".utf8)
                for (i, entry) in all.enumerated() {
                    if i > 0 { out.append(contentsOf: Array(",".utf8)) }
                    switch entry {
                    case .record(let r): out.append(try encoder.encode(r))
                    case .raw(let raw): out.append(raw)
                    }
                }
                out.append(contentsOf: Array("]".utf8))
                data = out
            }
            try data.write(to: url, options: .atomic)
        } catch {
            SessionFiles.log.error("写 \(url.path, privacy: .public) 失败：\(CardImporter.describe(error), privacy: .public)")
            return .writeFailed(CardImporter.describe(error))
        }
        if let now = stamp(url) { cache = (url.path, now, records) }
        return .written(movedCorrupt: moved)
    }

    /// 一次导出记对照的结果（水印页、无头 --watermark-batch 要分清「没对上」和「写失败」）。
    enum Outcome: Equatable {
        /// 记下了这一笔。
        case recorded(DeliveryRecord)
        /// 没有要记的：一张都没写出去，或者（水印页）写出去的原图都不是这一场的照片。
        case nothingMatched
        /// 有要记的，可是没记进去（关联值是给人看的那一句，批量页 lastError 也是它）。
        case failed(String)
    }

    /// 文件本身（设备号 + inode）：大小写、软链接、/tmp 和 /private/tmp 都骗不过。文件不在 = nil。
    static func fileID(_ path: String) -> String? {
        var st = stat()
        return stat(path, &st) == 0 ? "\(st.st_dev):\(st.st_ino)" : nil
    }

    /// `folder` 里还在的、记录里导出 JPG / 精华写进去的文件名（小写：APFS 默认不分大小写）。删掉了、挪走了的不算。
    /// 文件夹按本身（设备号 + inode）对；只 stat 末级名字对得上的那几条记录（别的可能在没挂上的盘上）。
    static func previousFiles(in folder: URL, records: [DeliveryRecord]) -> Set<String> {
        guard let key = fileID(folder.path) else { return [] }
        let exported = [DeliveryRecord.Kind.jpeg.rawValue, DeliveryRecord.Kind.highlights.rawValue]
        let leaf = folder.lastPathComponent.lowercased()
        let mine = records.filter {
            exported.contains($0.kind) && URL(fileURLWithPath: $0.folder).lastPathComponent.lowercased() == leaf
                && fileID($0.folder) == key
        }
        guard !mine.isEmpty, let present = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return Set(mine.flatMap { $0.files.map { $0.file.lowercased() } }).intersection(present.map { $0.lowercased() })
    }

    /// 这一场的一张照片（在主线程上从 BatchItem 抄出来，交给后台比对）。
    struct SessionPhoto {
        let id: String
        let rawPath: String
        let decodePath: String
    }

    /// 水印页写出去的（交付文件名, 原图路径）→ 这一场的哪一张：原图按文件本身（设备号 + inode）对。会 stat，放在后台跑 ——
    /// 场次在掉线的网络盘上时 stat 一次就可能卡几秒（refreshSessionAvailability 也为这个放到后台）。
    /// 先按文件名（去掉扩展名、不分大小写）挑候选，只 stat 写出去的那几张原图和名字对得上的场次照片：水印页导的照片和
    /// 这一场没关系时，一张场次照片都不 stat。代价：经过改了名的链接才指到这一场的原图认不出（不记，和对不上一样，不猜）。
    /// 同一个文件对上好几张时认场次里靠前的那张（和以前整场建表时一样）。`statFile` 只给自检数 stat 了哪些路径。
    static func matchByFile(_ sources: [(file: String, source: String)], photos: [SessionPhoto],
                            statFile: (String) -> String? = DeliveryLedger.fileID) -> [DeliveryRecord.File] {
        func stem(_ path: String) -> String {
            URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent.lowercased()
        }
        var byStem: [String: [Int]] = [:]
        for (index, photo) in photos.enumerated() {
            for name in Set([stem(photo.rawPath), stem(photo.decodePath)]) { byStem[name, default: []].append(index) }
        }
        var ids: [String: String?] = [:]
        func id(_ path: String) -> String? {
            if let known = ids[path] { return known }
            let found = statFile(path)
            ids[path] = .some(found)
            return found
        }
        return sources.compactMap { pair -> DeliveryRecord.File? in
            guard let candidates = byStem[stem(pair.source)], let key = id(pair.source) else { return nil }
            for index in candidates {
                let photo = photos[index]
                if id(photo.rawPath) == key || id(photo.decodePath) == key {
                    return DeliveryRecord.File(file: pair.file, id: photo.id, original: photo.rawPath)
                }
            }
            return nil
        }
    }
}

// MARK: - BatchStore：读写这一场的交付对照

extension BatchStore {
    var deliveryLedgerPath: URL { sessionDir.appendingPathComponent(DeliveryLedger.fileName) }

    /// 这一场导出过的交付对照，最早的在前。
    var deliveryRecords: [DeliveryRecord] { DeliveryLedger.load(deliveryLedgerPath) }

    /// 导出 JPG / 精华写完以后记一笔。`ledger` 是开工时这一场的 exports.json（导出途中不让切场次，开工时拿住更稳）。
    /// 一张都没写出去不记（`failed` 也不记：全名单在日志里）。原来那份解不开、挪开了的提醒一句（dataNotice）；读不出来、写不进去的报 lastError，
    /// 那一句也放在返回的 .failed 里（水印页拿它报在自己的状态栏上）。`failed` = 这次没写出去的那几张（EC-08，全名单）。
    @discardableResult
    func recordDelivery(_ kind: DeliveryRecord.Kind, folder: URL, files: [DeliveryRecord.File],
                        into ledger: URL, session: String? = nil, failed: [DeliveryRecord.Failure] = []) -> DeliveryLedger.Outcome {
        guard !files.isEmpty else { return .nothingMatched }
        let name = session ?? photoDir.map { "「\($0.lastPathComponent)」" } ?? ""
        let record = DeliveryRecord(kind: kind, folder: folder, files: files, failed: failed)
        let problem: String
        switch DeliveryLedger.append(record, to: ledger) {
        case .written(let moved):
            if let moved {
                addDataNotice("\(name)的交付对照 \(DeliveryLedger.fileName) 解不开（被手改过或写坏了），原件已挪成 " +
                              "\(moved.lastPathComponent)：以前导出的交付文件名，客户按它回复时认不出（这一次的照常记下了）")
            }
            return .recorded(record)
        case .refused(let why):
            problem = "交付对照（\(DeliveryLedger.fileName)）\(why)，这次没记、也没改写它"
        case .writeFailed(let why):
            problem = "交付对照（\(DeliveryLedger.fileName)）没写进去（\(why)）"
        }
        let text = problem + "：客户按这次导出的文件名回复时认不出"
        lastError = (lastError.map { $0 + "；" } ?? "") + text
        return .failed(text)
    }

    /// 水印页导出写完：原图按文件本身（设备号 + inode）对回这一场的照片，对上的记一笔。水印页的照片不一定是这一场的
    /// （拖进来的外部照片、切了场次）：对不上的不记，不按文件名猜 —— 别的日子同名的 DSCF7207 不能认成这一场的。
    /// 比对在后台（DeliveryLedger.matchByFile 要 stat，场次可能在网络盘上）；开始时拿住这一场的 exports.json 和名字，
    /// 中途切了场次也记进导出时开着的那一场。
    func recordWatermarkDelivery(folder: URL, files: [(file: URL, source: URL)]) async -> DeliveryLedger.Outcome {
        guard let dir = photoDir, !items.isEmpty, !files.isEmpty else { return .nothingMatched }
        let photos = items.map { DeliveryLedger.SessionPhoto(id: $0.id, rawPath: $0.rawPath, decodePath: $0.decodePath) }
        let sources = files.map { (file: $0.file.lastPathComponent, source: $0.source.path) }
        let ledger = deliveryLedgerPath
        let session = "「\(dir.lastPathComponent)」"
        let entries = await Task.detached(priority: .utility) {
            DeliveryLedger.matchByFile(sources, photos: photos)
        }.value
        return recordDelivery(.watermark, folder: folder, files: entries, into: ledger, session: session)
    }
}

extension WatermarkStore {
    /// 水印页导出写完交给批量页，记进当前场次的交付对照（AppModel 和无头 --watermark-batch 接上）。
    func recordDeliveries(into batch: BatchStore) {
        onDelivered = { [weak batch] folder, files in
            guard let batch else { return .nothingMatched }
            return await batch.recordWatermarkDelivery(folder: folder, files: files)
        }
    }
}
