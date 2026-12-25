import Foundation

/// 场次里按照片 id 记东西的那几份文件。同一个路径换了别的照片（ImageLoader.PreviousIDs.replaced）时，这些旧记录不能沿用：
/// 改判、客户选中、备注、XMP 记录、本地模型的判决会套到新照片上，重新分析以后移废片就按旧的改判走。
/// 不靠 BatchStore：无头 --analyze 走的也是这里。
enum SessionRecords {
    /// {id: 值}
    private static let dictFiles = ["overrides.json", "ai_overrides.json", "client_notes.json"]
    /// [id]
    private static let listFiles = ["accepted.json", "client_picks.json"]
    /// {results: [{id: …}]}
    private static let resultFiles = ["layer2_results.json", "appeal_results.json"]
    private static let xmpFile = "xmp_state.json"
    /// 确认表记录、交付对照：客户按编号 / 交付文件名回复时靠它们认回照片。那一条不删（编号是按位置数的），
    /// id 换成认不出的写法。
    private static let sheetFile = "proof_sheets.json"
    private static let exportFile = "exports.json"
    static let retiredPrefix = "已换掉·"

    /// 旧记录的备份目录名前缀（场次目录下）。
    static let backupPrefix = "replaced-"

    /// 这几份里一共记着哪些 id。
    static func recordedIDs(in sessionDir: URL) -> Set<String> {
        var ids = Set<String>()
        for name in dictFiles + listFiles + resultFiles + [xmpFile, sheetFile, exportFile] {
            guard let json = load(sessionDir.appendingPathComponent(name)) else { continue }
            _ = strip(name, json) { id in
                ids.insert(id)
                return false
            }
        }
        return ids
    }

    /// 把 `ids` 的记录从这几份里拿掉。动手之前先把要改的文件原样复制到场次目录下的 `replaced-<时间>/`（外加分析结果
    /// 和一份 id 清单）。返回备份目录；这几份里本来就没有它们 = nil、什么都不写。备份写不进去就抛错、一个文件都不改。
    /// 读不出来、解不开的那一份不动（打开场次时照它自己的规矩挪开 / 不写）。
    @discardableResult
    static func retire(_ ids: Set<String>, in sessionDir: URL) throws -> URL? {
        var changed: [(name: String, data: Data)] = []
        for name in dictFiles + listFiles + resultFiles + [xmpFile, sheetFile, exportFile] {
            guard let json = load(sessionDir.appendingPathComponent(name)) else { continue }
            var touched = false
            let stripped = strip(name, json) { id in
                guard ids.contains(id) else { return false }
                touched = true
                return true
            }
            guard touched else { continue }
            changed.append((name, try JSONSerialization.data(withJSONObject: stripped, options: [.sortedKeys])))
        }
        guard !changed.isEmpty else { return nil }

        let fm = FileManager.default
        let base = backupPrefix + SessionFiles.timestamp()
        var backup = sessionDir.appendingPathComponent(base)
        var n = 2
        while fm.fileExists(atPath: backup.path) {
            backup = sessionDir.appendingPathComponent("\(base)-\(n)")
            n += 1
        }
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        for name in changed.map(\.name) + ["manifest.json", "layer1_results.json"] {
            let source = sessionDir.appendingPathComponent(name)
            guard fm.fileExists(atPath: source.path) else { continue }
            try fm.copyItem(at: source, to: backup.appendingPathComponent(name))
        }
        try JSONSerialization.data(withJSONObject: ids.sorted()).write(to: backup.appendingPathComponent("ids.json"))
        for (name, data) in changed {
            try data.write(to: sessionDir.appendingPathComponent(name), options: .atomic)
        }
        return backup
    }

    private static func load(_ url: URL) -> Any? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// 按文件各自的形状走一遍，`drop(id)` 返回 true 的拿掉（确认表、交付对照是换名）。结构看不懂的原样返回。
    private static func strip(_ name: String, _ json: Any, drop: (String) -> Bool) -> Any {
        if dictFiles.contains(name) {
            guard var dict = json as? [String: Any] else { return json }
            for id in dict.keys.sorted() where drop(id) { dict[id] = nil }
            return dict
        }
        if listFiles.contains(name) {
            guard let list = json as? [Any] else { return json }
            return list.filter { ($0 as? String).map { !drop($0) } ?? true }
        }
        if resultFiles.contains(name) {
            guard var dict = json as? [String: Any], let rows = dict["results"] as? [Any] else { return json }
            dict["results"] = rows.filter { (($0 as? [String: Any])?["id"] as? String).map { !drop($0) } ?? true }
            return dict
        }
        if name == xmpFile {
            guard var dict = json as? [String: Any] else { return json }
            if var marks = dict["marks"] as? [String: Any] {
                for id in marks.keys.sorted() where drop(id) { marks[id] = nil }
                dict["marks"] = marks
            }
            for key in ["foreign", "sharedSidecar"] {
                if let list = dict[key] as? [String] { dict[key] = list.filter { !drop($0) } }
            }
            return dict
        }
        // 确认表：[{ids: [...]}]；交付对照：[{files: [{id}], failed: [{id}]}]
        func renamed(_ id: String) -> String {
            id.hasPrefix(retiredPrefix) || !drop(id) ? id : retiredPrefix + id
        }
        guard let records = json as? [Any] else { return json }
        return records.map { element -> Any in
            guard var record = element as? [String: Any] else { return element }
            if name == sheetFile {
                if let ids = record["ids"] as? [String] { record["ids"] = ids.map(renamed) }
            } else {
                for key in ["files", "failed"] {
                    guard let rows = record[key] as? [[String: Any]] else { continue }
                    record[key] = rows.map { row -> [String: Any] in
                        var row = row
                        if let id = row["id"] as? String { row["id"] = renamed(id) }
                        return row
                    }
                }
            }
            return record
        }
    }
}
