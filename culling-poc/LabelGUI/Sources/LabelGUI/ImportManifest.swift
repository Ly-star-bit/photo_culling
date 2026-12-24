import Foundation

// MARK: - 导入清单：每次导入留一份「哪些文件、多大、SHA-256 是什么」
//
// 复制时本来就算了整份的 SHA-256，以前比完就丢；留下来以后能查一个文件坏没坏、和卡上当时的是不是同一份。
// 放在数据目录的「导入清单」里，不放进拍摄文件夹（那是用户的，不往里添东西）。CSV，Excel / Numbers 直接打开；
// 一行里的 SHA-256 和 `shasum -a 256 <文件>` 打出来的一样。
enum ImportManifest {
    static let folderName = "导入清单"
    /// 最多留这么多份（按文件名，也就是按时间），多了删最早的。
    static let keep = 300

    static func folder(in dataDir: URL) -> URL { dataDir.appendingPathComponent(folderName, isDirectory: true) }

    /// 写一份。一个都没导进来 = 不写（nil）；写不了也不算导入出错（nil）。
    static func write(_ records: [CardImporter.Record], card: String, dataDir: URL, now: Date = Date()) -> URL? {
        guard !records.isEmpty else { return nil }
        let dir = folder(in: dataDir)
        let stamp = formatter("yyyyMMdd-HHmmss").string(from: now)
        let safe = card.map { "/:\\".contains($0) || $0.isNewline ? "_" : String($0) }.joined()
        let time = formatter("yyyy-MM-dd HH:mm:ss")
        var lines = ["导入时间,卡上的位置,导到了哪,字节,SHA-256,第二份备份"]
        for r in records {
            lines.append([time.string(from: r.at), r.source, r.target, String(r.size), r.sha256, r.backedUp ? "有" : ""]
                .map(field).joined(separator: ","))
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var url = dir.appendingPathComponent("\(stamp) \(safe).csv")
            var n = 2
            // 同一秒里两份（照片、视频各一份）：不盖掉前一份。
            while FileManager.default.fileExists(atPath: url.path) {
                url = dir.appendingPathComponent("\(stamp) \(safe) \(n).csv")
                n += 1
            }
            // 开头带 BOM：不带的话 Excel 打开中文是乱码。
            try Data(("\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n").utf8).write(to: url, options: .atomic)
            prune(dir)
            return url
        } catch {
            return nil
        }
    }

    private static func prune(_ dir: URL) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".csv") && $0.range(of: #"^\d{8}-\d{6} "#, options: .regularExpression) != nil }.sorted()
        for name in names.dropLast(keep) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
    }

    /// 带逗号、引号、换行的加引号；= + - @ 开头的前面垫一个 '：Excel 会把它当公式算。
    private static func field(_ text: String) -> String {
        let safe = text.first.map { "=+-@".contains($0) } == true ? "'" + text : text
        guard safe.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return safe }
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = format
        return f
    }
}
