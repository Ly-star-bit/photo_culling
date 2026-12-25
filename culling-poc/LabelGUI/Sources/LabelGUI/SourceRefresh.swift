import Foundation
import CoreGraphics
import ImageIO

extension Notification.Name {
    /// 有照片分析之后改过、预览刚按现在的文件重做了（userInfo "paths" = 这些照片的预览和原图路径）：
    /// 拼图、水印页丢掉旧图重画。
    static let sourcesReplaced = Notification.Name("cullingSourcesReplaced")
}

/// 分析之后原图被同名覆盖保存（修图存回原文件）：预览还是分析时那张，拼图屏幕上看到的和导出的不是一张图。
/// 打开场次、回到 app、导出拼图之前，按 layer1_results.json 记的 src_size / src_mtime 比一遍（只 stat），
/// 对不上的按现在的文件重做预览。判决、指标一个都不动（要重判点「重新分析」，它照旧按指纹发现这几张变了）。
/// 拍摄时间和分析时不一样的是同名换了别的照片，不是修图存回：预览不换（换了就成了新照片顶着旧照片的判决、客户选中）。
enum SourceRefresh {

    /// 场次目录 preview_sources.json 里的一条：预览现在是按哪一版原图做的（只记分析之后换过的照片）。
    struct Entry: Codable, Equatable {
        var size: Int
        var mtime: Double
        /// 记的时候预览文件的修改时间：之后重新分析把预览重写了，这一条就不算数了（以 layer1 为准）。
        var previewMtime: Double
        /// 这一版原图转正后的尺寸（修图时裁过，拼图里记着的尺寸要跟着换，不然照片会被拉变形）。
        var width: Int
        var height: Int
    }

    struct Photo: Sendable {
        let id: String
        /// 分析时解码的那个文件（manifest 的 decode_path）。
        let source: String
        let preview: String
    }

    struct Outcome: Sendable {
        /// 预览真的换了样子的。
        var replaced: [Photo] = []
        /// 原图变了、预览没能重做（文件还在拷、坏了、数据目录写不进）。
        var failed: [String] = []
        /// 同一个文件名换成了别的照片（拍摄时间对不上）的：预览留着分析时那张。
        var others: [String] = []

        var paths: [String] { replaced.flatMap { [$0.preview, $0.source] } }
    }

    static let fileName = "preview_sources.json"
    /// 同 AnalysisEngine 复用旧结果的容差。
    private static let tolerance = 1.0
    /// 同一时刻只让一处做（打开场次的后台那一遍和导出前那一遍）。
    private static let lock = NSLock()

    static func entries(in sessionDir: URL) -> [String: Entry] {
        guard let data = try? Data(contentsOf: sessionDir.appendingPathComponent(fileName)) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }

    /// 换过的照片现在多大。
    static func sizes(in sessionDir: URL) -> [String: CGSize] {
        entries(in: sessionDir).mapValues { CGSize(width: $0.width, height: $0.height) }
    }

    private static func save(_ changes: [String: Entry], in sessionDir: URL) {
        guard !changes.isEmpty else { return }
        let all = entries(in: sessionDir).merging(changes) { _, new in new }
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? data.write(to: sessionDir.appendingPathComponent(fileName), options: .atomic)
    }

    /// layer1 记的每张解码文件的大小、修改时间（老结果没记大小的只比时间；时间都没记的不比）。
    private static func analyzed(in sessionDir: URL) -> [String: (size: Int?, mtime: Double)] {
        guard let data = try? Data(contentsOf: sessionDir.appendingPathComponent("layer1_results.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = JSONRows.objects(json["results"]) else { return [:] }
        var out: [String: (size: Int?, mtime: Double)] = [:]
        for row in rows {
            guard let id = row["id"] as? String, let mtime = (row["src_mtime"] as? NSNumber)?.doubleValue else { continue }
            out[id] = ((row["src_size"] as? NSNumber)?.intValue, mtime)
        }
        return out
    }

    /// manifest 记的拍摄时间（到秒）。
    private static func shotTimes(in sessionDir: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: sessionDir.appendingPathComponent("manifest.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = JSONRows.objects(json["photos"]) else { return [:] }
        var out: [String: String] = [:]
        for row in rows {
            guard let id = row["id"] as? String, let time = row["capture_time"] as? String, time.count >= 19 else { continue }
            out[id] = String(time.prefix(19))
        }
        return out
    }

    /// 两边的拍摄时间都读得到、而且不一样 = 换了别的照片。哪边读不到都按修图算（没有 EXIF 的、修图软件抹掉时间的）。
    private static func isAnotherShot(_ source: URL, analyzed shot: String?) -> Bool {
        guard let shot, let now = SessionLocation.exifCaptureTime(source),
              now.hasPrefix("19") || now.hasPrefix("20") else { return false }
        return now != shot
    }

    /// 现在和预览对不上的照片（只 stat）。原图找不到的不算（那是另一回事，导出前检查会说）。
    static func stale(_ photos: [Photo], sessionDir: URL) -> [Photo] {
        guard !photos.isEmpty else { return [] }
        let analyzed = analyzed(in: sessionDir)
        guard !analyzed.isEmpty else { return [] }
        let recorded = entries(in: sessionDir)
        return photos.filter { photo in
            guard let now = ImageLoader.FileStamp.of(URL(fileURLWithPath: photo.source)),
                  let was = analyzed[photo.id] else { return false }
            if let entry = recorded[photo.id],
               let preview = ImageLoader.FileStamp.of(URL(fileURLWithPath: photo.preview)),
               abs(entry.previewMtime - preview.mtime) < 0.001 {
                return entry.size != now.size || abs(entry.mtime - now.mtime) >= tolerance
            }
            return (was.size.map { $0 != now.size } ?? false) || abs(was.mtime - now.mtime) >= tolerance
        }
    }

    /// 比一遍、对不上的按现在的文件重做预览。要解原图，别在主线程上大批地做。
    static func run(_ photos: [Photo], sessionDir: URL) -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        var out = Outcome()
        var changes: [String: Entry] = [:]
        let shots = shotTimes(in: sessionDir)
        for photo in stale(photos, sessionDir: sessionDir) {
            autoreleasepool {
                let source = URL(fileURLWithPath: photo.source)
                if isAnotherShot(source, analyzed: shots[photo.id]) {
                    out.others.append(photo.id)
                    return
                }
                let preview = URL(fileURLWithPath: photo.preview)
                let old = try? Data(contentsOf: preview)
                // 解码前后各看一次指纹（同分析）：还在往里写的文件解出来是半张灰的，这次先不动。
                guard let before = ImageLoader.FileStamp.of(source), let loaded = ImageLoader.load(source),
                      ImageLoader.FileStamp.of(source) == before,
                      !ImageLoader.fileTruncated(source),
                      ImageLoader.savePreview(loaded.display, to: preview),
                      let entry = entry(of: source, preview: preview, stamp: before) else {
                    out.failed.append(photo.id)
                    return
                }
                changes[photo.id] = entry
                // 只是修改时间变了、画面一个字节没变（整个文件夹拷过一次）的不算换过。
                if old != (try? Data(contentsOf: preview)) { out.replaced.append(photo) }
            }
        }
        save(changes, in: sessionDir)
        return out
    }

    /// 重新分析刚把这几张的预览重写过：记下现在的尺寸（拼图跟着改），指纹同时对上。
    static func record(_ photos: [Photo], sessionDir: URL) {
        lock.lock()
        defer { lock.unlock() }
        var changes: [String: Entry] = [:]
        for photo in photos {
            let source = URL(fileURLWithPath: photo.source)
            guard let stamp = ImageLoader.FileStamp.of(source),
                  let entry = entry(of: source, preview: URL(fileURLWithPath: photo.preview), stamp: stamp)
            else { continue }
            changes[photo.id] = entry
        }
        save(changes, in: sessionDir)
    }

    private static func entry(of source: URL, preview: URL, stamp: ImageLoader.FileStamp) -> Entry? {
        guard let image = CGImageSourceCreateWithURL(source as CFURL, nil),
              let size = WatermarkEngine.uprightSize(of: image),
              let written = ImageLoader.FileStamp.of(preview) else { return nil }
        return Entry(size: stamp.size, mtime: stamp.mtime, previewMtime: written.mtime,
                     width: size.width, height: size.height)
    }

    /// 重做完了的收尾：丢掉这几张的旧图缓存，告诉拼图、水印页。
    @MainActor
    static func announce(_ outcome: Outcome) {
        guard !outcome.replaced.isEmpty else { return }
        ThumbCache.invalidate(paths: outcome.paths)
        NotificationCenter.default.post(name: .sourcesReplaced, object: nil, userInfo: ["paths": outcome.paths])
    }

    /// 状态栏那句（没有换过、没有做不了的 = nil）。
    static func notice(_ outcome: Outcome) -> String? {
        var parts: [String] = []
        if !outcome.replaced.isEmpty {
            let list = FailureNames.list(outcome.replaced.map(\.id), unit: "张")
            parts.append("\(outcome.replaced.count) 张照片分析之后改过，预览已按现在的文件重做（\(list)）；判决还是按原来的内容，要重判点「重新分析」")
        }
        if !outcome.failed.isEmpty {
            let list = FailureNames.list(outcome.failed, unit: "张")
            parts.append("\(outcome.failed.count) 张分析之后改过、预览没能重做（\(list)）：屏幕上看到的还是旧的")
        }
        if !outcome.others.isEmpty {
            let list = FailureNames.list(outcome.others, unit: "张")
            parts.append("\(outcome.others.count) 张同名文件换成了别的照片（\(list)），预览还是分析时那张；点「重新分析」")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "；")
    }
}
