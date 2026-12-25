import Foundation
import os

// MARK: - 场次目录里的小文件：读坏了不静默当空（全项目审查 S02）
//
// 判决（overrides.json / accepted.json）、客户选中、机身对时、阈值、确认表记录、拼图工程都是 KB 级的 JSON，每次整份
// 重写。以前读的时候「文件不存在」和「在、但解不开」走同一条路 —— 当空的，下一次保存就把原件整份盖掉（按一次 1/2/3
// 一场几百条人工改判就没了）。现在先分清这两种：解不开的照存储卡导入账本（CardImporter.Ledger.load）挪成
// `<名字>.corrupt-<时间>.json` 保住原件、提示，然后从空的开始；读不出来（权限、I/O）或者挪不动的，这一场不写它。

enum SessionFiles {
    static let log = Logger(subsystem: "local.culling.labelgui", category: "persist")

    /// 读一份 JSON 的结果。
    enum Read<T> {
        /// 没有这个文件（新场次的常态，不是错）。
        case missing
        case ok(T)
        /// 在、但解不开（手改坏了、截断、零长度）。关联值 = 原件挪到了哪；nil = 挪不动（或者调用方说了不挪）。
        case corrupt(URL?)
        /// 在、但读不出来（权限、I/O；关联值是给人看的原因）：没挪，原件还在原处，不能拿空的去盖它。
        case unreadable(String)
    }

    /// `moveAside: false`：只看不动（导入框每敲一个字都要读一次确认表记录，那条路不挪文件）。`stamp` 见 moveAside。
    /// `decoder`：要特别设置的（ai_overrides.json 的时间是 ISO 8601）。
    static func read<T: Decodable>(_ type: T.Type, at url: URL, moveAside: Bool = true, stamp: String? = nil,
                                   decoder: JSONDecoder = JSONDecoder()) -> Read<T> {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            log.error("读不出 \(url.path, privacy: .public)：\(error.localizedDescription, privacy: .public)")
            return .unreadable(CardImporter.describe(error))
        }
        if let value = try? decoder.decode(T.self, from: data) { return .ok(value) }
        guard moveAside else { return .corrupt(nil) }
        return .corrupt(self.moveAside(url, stamp: stamp))
    }

    /// 挪成同一个目录下的 `<名字>.corrupt-<yyyyMMdd-HHmmss>.<扩展名>`，同名已有就加 -2、-3（不盖掉上一次挪开的）。
    /// `stamp` 给定时用它：overrides.json 和 accepted.json 一起挪，时间一样好配对。返回挪到了哪；挪不动 = nil。
    @discardableResult
    static func moveAside(_ url: URL, stamp: String? = nil) -> URL? {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = "\(url.deletingPathExtension().lastPathComponent).corrupt-\(stamp ?? timestamp())"
        func named(_ name: String) -> URL { dir.appendingPathComponent(ext.isEmpty ? name : "\(name).\(ext)") }
        var target = named(base)
        var n = 2
        while fm.fileExists(atPath: target.path) {
            target = named("\(base)-\(n)")
            n += 1
        }
        do {
            try fm.moveItem(at: url, to: target)
            log.notice("解不开，挪成 \(target.path, privacy: .public)")
            return target
        } catch {
            log.error("解不开、也挪不动 \(url.path, privacy: .public)：\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    static func timestamp(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: date)
    }

    /// 打开这一场以后第一次改写某个文件之前复制一份 `<名字>.bak`（照 LabelStore 的 backedUpSinceLoad）：这一次
    /// 打开以后被改坏、改空了，打开时的那一版还在。只留一份（下次打开再换）。复制失败只记日志，不挡保存：
    /// 盘满了接下来的写本来也会失败、会报出来。
    @discardableResult
    static func backup(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return true }
        let bak = url.appendingPathExtension("bak")
        do {
            if fm.fileExists(atPath: bak.path) { try fm.removeItem(at: bak) }
            try fm.copyItem(at: url, to: bak)
            return true
        } catch {
            log.error("备份 \(url.lastPathComponent, privacy: .public) 失败：\(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// 写失败只记日志的那几样（阈值、场次索引、确认表记录：丢了能自己补回来，不值得一条红条）。
    @discardableResult
    static func writeLogged(_ data: Data, to url: URL) -> Bool {
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            log.error("写 \(url.path, privacy: .public) 失败：\(CardImporter.describe(error), privacy: .public)")
            return false
        }
    }

    /// 删一个文件；本来就没有不算错（别的错照样抛：删不掉的话重开以后旧数据会回来）。
    static func remove(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
            return
        }
    }
}

// MARK: - sessions.json：一条一条解，坏的原样留着（审查 S02c）

/// 「最近场次」的索引文件解出来的样子。以前整份用 JSONDecoder 解 [SessionEntry]，一条缺了 name 整份就当空的；
/// 下一次打开有结果的场次，索引被整份覆盖成 1 条，紧接着 pruneOrphanedSessions 把别的场次的预览都删了。
/// 现在一条一条解：解得开的进菜单，解不开、但认得出是哪一场的原样留在文件里（不进菜单），它们的场次也不清预览。
/// 连是哪一场都认不出的（null、{}、既没有 key 也没有 path）丢掉：对不上任何场次目录、保护不了谁的预览，原样留着的话
/// 每次都写回去，MCP 那边永远报 sessions_index_unreadable，只有「全部清除」清得掉（审查跟进）。
struct SessionsIndexFile {
    struct Unknown: Equatable {
        /// 这一条原样的 JSON。
        let raw: Data
        /// 能认出来的场次 key（有 key 用 key；只有 path 就按 path 算，和 sessionKey 一样）：pruneOrphanedSessions 跳过它。
        let key: String?
        /// 这一条里写着的照片文件夹（有的话）：提示里点名「重新打开哪个文件夹」。
        var path: String? = nil
    }

    var entries: [BatchStore.SessionEntry] = []
    var unknown: [Unknown] = []
    /// 认不出是哪一场、丢掉了的条数（只记日志）。
    var dropped = 0

    var unknownKeys: Set<String> { Set(unknown.compactMap(\.key)) }

    /// 提示里点名读不懂的那几条是哪个文件夹：最多 3 个，多的说「等 N 条」；一个路径都没有 = nil。
    var unknownFoldersText: String? {
        let paths = unknown.compactMap(\.path)
        guard !paths.isEmpty else { return nil }
        let shown = paths.prefix(3).joined(separator: "、")
        return paths.count > 3 ? "\(shown) 等 \(paths.count) 个" : shown
    }

    /// nil = 整份解不开（不是 JSON 数组：截断、零长度、手改坏了括号）。
    static func decode(_ data: Data) -> SessionsIndexFile? {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        var out = SessionsIndexFile()
        let decoder = JSONDecoder()
        for element in array {
            // sortedKeys：同一条每次序列化出来一字不差（写回去、和盘上的比对都靠它）。
            guard let raw = try? JSONSerialization.data(withJSONObject: element, options: [.fragmentsAllowed, .sortedKeys])
            else { continue }
            if let entry = try? decoder.decode(BatchStore.SessionEntry.self, from: raw) {
                out.entries.append(entry)
            } else if let key = recoverKey(element) {
                let path = ((element as? [String: Any])?["path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                out.unknown.append(Unknown(raw: raw, key: key, path: path))
            } else {
                out.dropped += 1
            }
        }
        return out
    }

    private static func recoverKey(_ element: Any) -> String? {
        guard let dict = element as? [String: Any] else { return nil }
        if let key = dict["key"] as? String, !key.isEmpty { return key }
        if let path = dict["path"] as? String, !path.isEmpty {
            return BatchStore.sessionKey(for: URL(fileURLWithPath: path))
        }
        return nil
    }

    /// 写回去的样子：解得开的在前（JSONEncoder，和以前一样），读不懂的原样接在后面。没有读不懂的就和以前一字不差。
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        guard !unknown.isEmpty else { return try encoder.encode(entries) }
        let parts = try entries.map { try encoder.encode($0) } + unknown.map(\.raw)
        var out = Data("[".utf8)
        for (i, part) in parts.enumerated() {
            if i > 0 { out.append(contentsOf: Array(",".utf8)) }
            out.append(part)
        }
        out.append(contentsOf: Array("]".utf8))
        return out
    }
}

/// 「最近场次」只留 15 场，场次结果却一直留着。掉出菜单以后照片文件夹改了名、挪了位置：按路径算的 key 对不上、菜单里又
/// 没有它的书签，打开是一个空场次，数据还在 sessions/<key> 却找不回来。这里另存一份不截断的书签索引
/// （dataDir/session_bookmarks.json，格式同 sessions.json），打开一个还没有结果的文件夹时找它（movedSessionEntry）。
enum SessionBookmarks {
    static let fileName = "session_bookmarks.json"

    static func load(dataDir: URL) -> [BatchStore.SessionEntry] {
        guard let data = try? Data(contentsOf: dataDir.appendingPathComponent(fileName)) else { return [] }
        return SessionsIndexFile.decode(data)?.entries ?? []
    }

    /// 按 key 合进去（新的盖旧的；新的没带书签就留着旧书签）。
    static func record(_ entries: [BatchStore.SessionEntry], dataDir: URL) {
        update(dataDir: dataDir) { byKey in
            for var entry in entries {
                if entry.bookmark == nil { entry.bookmark = byKey[entry.key]?.bookmark }
                byKey[entry.key] = entry
            }
        }
    }

    /// 这几场的结果整份删掉了（「全部清除」）。
    static func remove(_ keys: [String], dataDir: URL) {
        update(dataDir: dataDir) { byKey in
            for key in keys { byKey[key] = nil }
        }
    }

    /// 读出来、改、写回去。读不出来的不写；整份解不开的挪开重建（这份丢了只是少了找回的线索，不打扰用户）。
    private static func update(dataDir: URL, _ change: (inout [String: BatchStore.SessionEntry]) -> Void) {
        let url = dataDir.appendingPathComponent(fileName)
        var index = SessionsIndexFile()
        if FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url) else { return }
            if let decoded = SessionsIndexFile.decode(data) {
                index = decoded
            } else if SessionFiles.moveAside(url) == nil {
                return
            }
        }
        var byKey = Dictionary(index.entries.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        change(&byKey)
        index.entries = byKey.values.sorted { ($0.lastAnalyzed, $0.key) > ($1.lastAnalyzed, $1.key) }
        if let data = try? index.encoded() { SessionFiles.writeLogged(data, to: url) }
    }
}
