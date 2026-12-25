import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 相机设成 Adobe RGB 直出的 JPEG（DCF 选项文件）：不嵌 ICC，只在 EXIF 里写 ColorSpace = 0xFFFF（未校准），
/// 互通 IFD 的索引是 "R03"。ImageIO 不认这一套（互通 IFD 它根本不给），当成 sRGB 解 —— 转 sRGB 时什么也没转，
/// 出来发灰。认出来以后只换解码图的色彩空间标签（像素不动），画进 sRGB 画布、或按源色彩写文件时自然就对了。
///
/// 条件全满足才认（少一个都照旧）：JPEG、没嵌 ICC、EXIF ColorSpace 0xFFFF、互通索引 R03。带 ICC 的、普通
/// sRGB 的照片走不到这里，一个像素都不变。
///
/// 接在：共用解码 UprightDecode.thumbnail（拼图 / 相册、水印、看片大图、连拍放大、确认表、MCP 的图）、分析预览
/// （ImageLoader.load 另出一张认过色彩的给 savePreview；量指标用的像素不动，判决不变）、批量页导出 JPG。
enum CameraColor {
    /// 这个文件该按什么色彩空间认；nil = 按 ImageIO 解的算（绝大多数照片）。先看属性（便宜），对上了才翻文件。
    static func assumed(at url: URL) -> CGColorSpace? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { assumed(url: url, source: $0) }
    }

    static func assumed(url: URL, source: CGImageSource, props: [CFString: Any]? = nil) -> CGColorSpace? {
        guard (CGImageSourceGetType(source) as String?) == UTType.jpeg.identifier,
              let props = props ?? (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]),
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              (exif[kCGImagePropertyExifColorSpace] as? Int) == 0xFFFF,
              isAdobeOption(jpeg: url) else { return nil }
        return CGColorSpace(name: CGColorSpace.adobeRGB1998)
    }

    /// 文件里没有 ICC 段、互通索引是 R03。
    static func isAdobeOption(jpeg url: URL) -> Bool {
        guard WatermarkEngine.jpegSegment(of: url, marker: 0xE2, header: Data("ICC_PROFILE\0".utf8)) == nil,
              let tiff = WatermarkEngine.jpegSegment(of: url, marker: 0xE1, header: Data("Exif\0\0".utf8))
        else { return false }
        return interopIndex(tiff) == "R03"
    }

    /// EXIF 的 TIFF 结构里：IFD0 → ExifIFD（0x8769）→ 互通 IFD（0xA005）→ 索引（0x0001）。读不出 = nil。
    static func interopIndex(_ tiff: Data) -> String? {
        let b = [UInt8](tiff)
        guard b.count >= 8, b[0] == b[1], b[0] == 0x49 || b[0] == 0x4D else { return nil }
        let little = b[0] == 0x49
        func number(_ at: Int, _ width: Int) -> Int? {
            guard at >= 0, at + width <= b.count else { return nil }
            var value = 0
            for k in 0..<width { value = value << 8 | Int(b[little ? at + width - 1 - k : at + k]) }
            return value
        }
        /// `ifd` 里 `tag` 那一条的值域在哪。
        func field(_ tag: Int, in ifd: Int) -> Int? {
            guard let count = number(ifd, 2) else { return nil }
            for k in 0..<count {
                let at = ifd + 2 + 12 * k
                guard let found = number(at, 2) else { return nil }
                if found == tag { return at + 8 }
            }
            return nil
        }
        guard number(2, 2) == 42, let ifd0 = number(4, 4),
              let exifAt = field(0x8769, in: ifd0), let exif = number(exifAt, 4),
              let interopAt = field(0xA005, in: exif), let interop = number(interopAt, 4),
              let index = field(0x0001, in: interop), index + 3 <= b.count else { return nil }
        // "R03\0" 正好 4 字节，就放在值域里。
        return String(bytes: b[index..<index + 3], encoding: .ascii)
    }
}
