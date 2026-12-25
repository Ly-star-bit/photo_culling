import Foundation

// MARK: - 客户回复里「长得像编号、其实不是」的数字（优化分析第二轮 1）
//
// 微信里回的挑片结果常带着别的数字：列表序号（「1、DSCF7212⏎2、DSCF7214」）、张数（「总共 2 张」）、时间日期
// （「周六 3 点」「12月24日」）、存重名文件时系统加的「(1)」。以前都按确认表编号认，表上第 1、2、3 张被悄悄选进来。
// 这里把它们找出来、在认照片用的那一份里抹成空格（一个字符换一个空格，位置不动），备注照旧从客户原话里取。
// 抹掉的每一样都记下来、在导入预览里列给摄影师看：宁可让人多看一眼，不悄悄扔。

enum ReplyNumbers {
    /// 认照片要用到的这一场的事（ClientReply 的 Lookup 给）。
    struct Session {
        /// 整个名字（含扩展名或不含）就是这一场的文件（重名也算）。
        let isFile: (String) -> Bool
        /// 认得出的照片：文件名，或全场有这个号的 ≥3 位文件号。
        let isPhoto: (String) -> Bool
        /// 长得像文件名（这一场没有也算：打错的、别的场次的）。
        let looksLikeFile: (String) -> Bool
    }

    struct Line {
        /// 记号（列表序号、文件名后的 (1)）抹掉了：备注从这一份上数从哪儿开始。
        var clean: String
        /// 记号、张数、时间日期都抹掉了：认照片看这一份。
        var visible: String
    }

    struct Result {
        var lines: [Line] = []
        /// 当成列表序号跳过的数字，按出现顺序。
        var markers: [String] = []
        /// 当成张数、时间日期、单位跳过的原文。
        var others: [String] = []
        /// 「DSCF7207(1).jpg」按去掉括号的名字认的：原文。
        var suffixes: [String] = []
    }

    /// 这一场里名字本身带括号、空格的文件（「DSCF7207(1).jpg」真有这个文件）：这几个字符换成占位符，切词时不被拆开。
    private static let openMark: Unicode.Scalar = "\u{1}"
    private static let closeMark: Unicode.Scalar = "\u{2}"
    private static let spaceMark: Unicode.Scalar = "\u{3}"

    /// 一截字是不是只有张数（「1张」「共 2 张」）：文件名后面只跟着它的，不当备注。
    static func isOnlyCount(_ s: String) -> Bool {
        s.range(of: #"^\s*(?:(?:总共|一共|合计|共计|总计|共|这|要)\s*)?[0-9]+\s*[张張幅]\s*[。.!?]*$"#,
                options: .regularExpression) != nil
    }

    static func unprotect(_ s: String) -> String {
        guard s.unicodeScalars.contains(where: { $0.value >= 1 && $0.value <= 3 }) else { return s }
        var out = String.UnicodeScalarView()
        for c in s.unicodeScalars {
            switch c {
            case openMark: out.append("(")
            case closeMark: out.append(")")
            case spaceMark: out.append(" ")
            default: out.append(c)
            }
        }
        return String(out)
    }

    // MARK: 扫描

    /// 一行正在改的字：`text` 和它的每个字符一一对应，改字符不改个数。
    private struct Buffer {
        var scalars: [Unicode.Scalar]
        var text: String { String(String.UnicodeScalarView(scalars)) }

        mutating func blank(_ range: Range<Int>) {
            for i in range where i >= 0 && i < scalars.count { scalars[i] = " " }
        }

        func piece(_ range: Range<Int>) -> String { String(String.UnicodeScalarView(scalars[range])) }
    }

    /// 正则在这一行里的一处：整段和各组都换成按字符数的区间。
    private struct Match {
        let range: Range<Int>
        let groups: [Range<Int>?]
    }

    private static func matches(_ regex: NSRegularExpression, _ buffer: Buffer) -> [Match] {
        let text = buffer.text
        let found = regex.matches(in: text, range: NSRange(location: 0, length: text.utf16.count))
        guard !found.isEmpty else { return [] }
        // UTF-16 位置 → 第几个字符（一行里匹配很多时，逐个从头数是平方的）。
        var scalarAt = [Int](repeating: 0, count: text.utf16.count + 1)
        var utf16 = 0
        for (index, scalar) in text.unicodeScalars.enumerated() {
            for k in 0..<UTF16.width(scalar) { scalarAt[utf16 + k] = index }
            utf16 += UTF16.width(scalar)
        }
        scalarAt[utf16] = buffer.scalars.count
        func convert(_ r: NSRange) -> Range<Int>? {
            r.location == NSNotFound ? nil : scalarAt[r.location]..<scalarAt[r.location + r.length]
        }
        return found.compactMap { m -> Match? in
            guard let whole = convert(m.range) else { return nil }
            return Match(range: whole, groups: (0..<m.numberOfRanges).map { convert(m.range(at: $0)) })
        }
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // 都是写死的式子；写错了自检里当场就崩。
        try! NSRegularExpression(pattern: pattern)
    }

    /// 一个词停在哪儿（和 ClientReply.separators 里聊天常用的那些一致）。
    private static let wordClass = #"[^\s,，、;；:：。!！?？()（）\[\]【】<>《》|]"#

    // 「DSCF7207(1)」「DSCF7207 (1).jpg」：前面紧挨着一个名字（中间至多一个空格），括号里一两位数。
    private static let suffixPattern = regex("(\(wordClass)*[0-9A-Za-z_])( ?)\\( ?[0-9]{1,2} ?\\)"
                                             + "(\\.[A-Za-z][A-Za-z0-9]{1,3}(?![A-Za-z0-9]))?")
    private static let asciiTail = regex(#"[A-Za-z0-9_\-.]*[0-9A-Za-z_]$"#)
    // 「1.」「1)」「(1)」「①」「1️⃣」后面跟着一个名字：只可能是序号（列编号不这么写）。
    private static let markPattern = regex("(?<![0-9A-Za-z_.\\-/])(\\( ?[0-9]{1,2} ?\\)|[0-9]{1,2} ?[.)]"
                                           + "|[\u{2460}-\u{249B}]|[0-9]\u{FE0F}?\u{20E3})[ \t]*(?=(\(wordClass)+))")
    // 行首的序号（要好几行连着数才算，见 sequence）：「1、」「1，」「1：」「1-」「第1张：」「(1)」「图1」「1 」。
    private static let leadPatterns: [(regex: NSRegularExpression, namesOnly: Bool)] = [
        (regex(#"^\s*(?:第\s*)?([0-9]{1,2})(?:\s*[张張个幅])?\s*[、,:.)]+\s*"#), false),
        (regex(#"^\s*\(\s*([0-9]{1,2})\s*\)\s*"#), false),
        (regex(#"^\s*(?:照片|图片|相片|图)\s*([0-9]{1,2})\s*[、,:.)]?\s*"#), false),
        // 只用 - 或空格隔开的：后面得是名字才算（「1-12」是范围，「12 35」是两张）。
        (regex(#"^\s*(?:第\s*)?([0-9]{1,2})(?:\s*[张張个幅])?\s*-+\s*(?![0-9])"#), true),
        (regex(#"^\s*(?:第\s*)?([0-9]{1,2})(?:\s*[张張个幅])?\s+"#), true),
    ]
    // 同一行里接着列的：「1、DSCF7212 2、DSCF7214」。
    private static let inlinePattern = regex(#"(?<=[\s,、;。])([0-9]{1,2})\s*[、.)]\s*(?=[A-Za-z_])"#)

    /// 范围的连接号：「3-5」「3 - 5」「3~5」「3到5」。只有一边空格的「7212 -1」是另一个负数，不是范围。
    private static let rangeJoin = #"(?:-|\s+-\s+|\s*(?:[~～–—]|至|到)\s*)"#
    private static let countPattern = regex(#"((?:(?:总共|一共|合计|共计|总计|共|就这|这|那|以上|上面|下面|其中|"#
                                            + #"要|选了|挑了|加|再加|超了|超出|还差|还剩)\s*)?)"#
                                            + "(?<![0-9A-Za-z_])([0-9]+(?:" + rangeJoin + "[0-9]+)?)\\s*[张張幅]")
    /// 「第12张」「第2、3张」「第2至4张」「第12张和35张」：说的是第几张。
    private static let ordinalBefore = regex(#"第\s*(?:[0-9]+\s*[张張号號]?\s*(?:[、,和跟与及]|至|到|[-~～])\s*)*$"#)
    private static let rangeCountBefore = regex(#"(?:要|选|挑|约|大概|差不多|左右)\s*$"#)
    private static let itemBefore = regex(#"([A-Za-z0-9_.\-]*[0-9A-Za-z_])\s*[号號]?\s*(还有|以及|[、和跟与及,])\s*$"#)
    private static let digitRuns = regex(#"[0-9]+"#)

    /// 张数以外不是编号的数字。`(?<…)` 前面挨着字母数字的不算（「DSCF7207」里的数字）；后面挨着汉字的单位要列出能接什么
    /// （「12 点亮眼睛」「3 天空换蓝」「12 日系一点」是修图要求，不是时间）。
    private static let otherPatterns: [NSRegularExpression] = {
        let n = #"(?<![0-9A-Za-z_])(?<![0-9A-Za-z_]-)[0-9]+(?:\.[0-9]+)?(?:"# + rangeJoin + #"[0-9]+(?:\.[0-9]+)?)?"#
        let end = #"$|[^\p{Han}0-9A-Za-z]"#
        let head = #"(?<![0-9A-Za-z_.])"#
        return [
            // 日期、钟点、星期。
            head + #"(?:19|20)[0-9]{2}\s*(?:[-./]\s*[0-9]{1,2}\s*[-./]\s*[0-9]{1,2}"#
                + #"|年(?:\s*[0-9]{1,2}\s*月)?(?:\s*[0-9]{1,2}\s*[日号號])?)(?![0-9])"#,
            head + #"[0-9]{1,2}\s*月\s*[0-9]{1,2}(?:\s*(?:[-~～]|至|到)\s*[0-9]{1,2})?(?:\s*[日号號])?"#,
            head + #"[0-9]{1,2}:[0-5][0-9](?![0-9])"#,
            #"(?:周|星期|礼拜)\s*[0-9](?![0-9A-Za-z_])"#,
            #"(?:上午|下午|晚上|中午|早上|凌晨|今天|明天|后天|(?:周|星期|礼拜)[一二三四五六日天0-9])\s*[0-9]{1,2}\s*[点點时](?:半|多|钟|左右)?"#,
            // 带单位的。
            n + #"\s*[点點](?:[0-5]?[0-9]分?|(?="# + end + "|半|钟|多|左右|前|后|之前|以后|到|至|见|吧|取|拍|来))",
            n + #"\s*时(?="# + end + "|左右|前|后|候|见)",
            n + #"\s*(?:分钟|秒钟|个?\s*(?:小时|钟头)|个\s*(?:月|星期|礼拜))"#,
            n + #"\s*月(?="# + end + "|份|底|初|中旬|上旬|下旬|前|之前|以前|后|左右)",
            n + #"\s*日(?="# + end + "|前|之前|以前|左右|后|能|发|交|取|拿|给|上午|下午|晚上|中午|早上|那天|晚|早)",
            n + #"\s*[号號](?=楼|线|馆|厅|房|室|门|之前|以前|前[发交给能要取]|(?:上午|下午|晚上|中午|早上)\s*[0-9])"#,
            n + #"\s*天(?="# + end + "|内|后|前|之内|以内|左右|能|吧|可以|时间|就)",
            n + #"\s*周(?="# + end + "|内|后|左右)",
            n + "个(?=" + end + "|版|人|小时|月|星期|礼拜)",
            n + "(?:位|人|次)(?=" + end + "|老师|朋友|客人|合照|合影|修改|吧)",
            n + #"\s*(?:(?:元|块钱)(?![气旦素])|块(?="# + end + "|吧|左右|钱))",
            n + #"\s*寸(?!头)"#,
            n + "(?:套|本|页|版|份|组|岁|折|度|米)(?=" + end + "|吧|左右|的|精修|相册|衣服|服装)",
            n + #"\s*(?:%|倍|档(?!案)|像素|(?:[Kk]|[MmGg][Bb]|px|mm|cm)(?![A-Za-z]))"#,
            // 「DSCF7212 *2」「×3」：要几份。
            #"[*×]\s*[0-9]{1,2}(?![0-9A-Za-z_])"#,
            #"(?:总共|一共|合计|共计|总计|套餐)\s*[0-9]+(?=\s*(?:$|[。!?)]))"#,
        ].map { regex($0) }
    }()

    static func scan(_ lines: [String], session: Session) -> Result {
        var result = Result()
        var clean = lines.map { Buffer(scalars: Array($0.unicodeScalars)) }
        var visible = clean
        for index in lines.indices {
            suffixes(&clean[index], &visible[index], session: session, result: &result)
            marks(&clean[index], &visible[index], session: session, result: &result)
            counts(&visible[index], session: session, result: &result)
            units(&visible[index], result: &result)
        }
        sequence(&clean, &visible, session: session, result: &result)
        result.lines = lines.indices.map { Line(clean: clean[$0].text, visible: visible[$0].text) }
        return result
    }

    private static func suffixes(_ clean: inout Buffer, _ visible: inout Buffer, session: Session, result: inout Result) {
        for match in matches(suffixPattern, visible) {
            guard var stemRange = match.groups[1] else { continue }
            func stemKind(_ stem: String) -> Int { session.isPhoto(stem) ? 2 : (session.looksLikeFile(stem) ? 1 : 0) }
            var stem = visible.piece(stemRange)
            // 「还有DSCF7207(1)」：汉字贴着名字时只取后面那截字母数字。
            if stemKind(stem) == 0 {
                let tail = Buffer(scalars: Array(stem.unicodeScalars))
                guard let ascii = matches(asciiTail, tail).first?.range else { continue }
                stemRange = (stemRange.lowerBound + ascii.lowerBound)..<stemRange.upperBound
                stem = visible.piece(stemRange)
            }
            let full = stemRange.lowerBound..<match.range.upperBound
            let text = visible.piece(full)
            let real = session.isFile(text)
            if !real && stemKind(stem) == 2 {
                let cut = stemRange.upperBound..<match.range.upperBound
                clean.blank(cut)
                visible.blank(cut)
                result.suffixes.append(text)
            } else if real || stemKind(stem) == 1 {
                // 真有这个文件，或者这一场认不出这个名字：整个名字当一个词（认它，或者整个进「没认出」）。
                for i in full {
                    let mark: Unicode.Scalar?
                    switch visible.scalars[i] {
                    case "(": mark = openMark
                    case ")": mark = closeMark
                    case " ": mark = spaceMark
                    default: mark = nil
                    }
                    if let mark {
                        clean.scalars[i] = mark
                        visible.scalars[i] = mark
                    }
                }
            }
        }
    }

    private static func marks(_ clean: inout Buffer, _ visible: inout Buffer, session: Session, result: inout Result) {
        for match in matches(markPattern, visible) {
            guard let mark = match.groups[1], let next = match.groups[2] else { continue }
            let token = visible.piece(next).trimmingCharacters(in: CharacterSet(charactersIn: ".…"))
            let glyph = visible.scalars[mark.lowerBound].value
            let circled = (0x2460...0x249B).contains(glyph) || visible.piece(mark).unicodeScalars.contains("\u{20E3}")
            let named = session.isPhoto(token) || session.looksLikeFile(token)
                || (circled && token.contains(where: \.isNumber))
            guard named, !session.isFile(visible.piece(mark.lowerBound..<next.upperBound)) else { continue }
            let digits = visible.piece(mark).filter { $0.isASCII && $0.isNumber }
            result.markers.append(digits.isEmpty ? visible.piece(mark) : digits)
            clean.blank(mark)
            visible.blank(mark)
        }
    }

    private static func counts(_ visible: inout Buffer, session: Session, result: inout Result) {
        for match in matches(countPattern, visible) {
            guard let prefix = match.groups[1], let number = match.groups[2] else { continue }
            let value = visible.piece(number)
            if prefix.isEmpty {
                if isPhotoNumber(visible, number: number, session: session) { continue }
            } else if value.count >= 3 && session.isPhoto(value) {
                continue   // 「这7212张」：文件号
            }
            result.others.append(visible.piece(match.range).trimmingCharacters(in: .whitespaces))
            visible.blank(match.range)
        }
    }

    /// 「N张」前面没有「总共」这类词：N 说的是第几张（true），还是几张（false）。
    private static func isPhotoNumber(_ line: Buffer, number: Range<Int>, session: Session) -> Bool {
        let before = Buffer(scalars: Array(line.scalars[..<number.lowerBound]))
        let value = line.piece(number)
        if !matches(ordinalBefore, before).isEmpty { return true }
        // 范围：「12-15张都要」是编号，「要 20-30 张」是张数。
        if !value.allSatisfy({ $0.isASCII && $0.isNumber }) { return matches(rangeCountBefore, before).isEmpty }
        if value.count >= 3 && session.isPhoto(value) { return true }
        // 接在一串编号后面（「12、35张都要」）算编号；接在文件名后面（「DSCF7212、2张」）是张数。
        guard let match = matches(itemBefore, before).first, let item = match.groups[1], let joiner = match.groups[2]
        else { return false }
        let previous = before.piece(item)
        guard previous.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "-") }), previous.count <= 3 else { return false }
        // 「12，35，2张」：逗号后面的数正好是前面列了几个，是在报张数。
        if before.piece(joiner) == "," {
            let listed = matches(digitRuns, before).count
            if listed >= 2 && Int(value) == listed { return false }
        }
        return true
    }

    /// 「12/24」是日期，不当编号；「12/35」「12/35/38」不像日期，斜杠当分隔（以前整串只认最后一个数）。
    private static let slashed = regex(#"(?<![0-9A-Za-z_./])[0-9]{1,4}(?:/[0-9]{1,4})+(?![0-9A-Za-z_./])"#)

    private static func slashes(_ visible: inout Buffer, result: inout Result) {
        for match in matches(slashed, visible) {
            let parts = visible.piece(match.range).split(separator: "/").map { Int($0) ?? 0 }
            let monthDay = parts.count == 2 && (1...12).contains(parts[0]) && (1...31).contains(parts[1])
            let dated = parts.count == 3 && (parts[0] > 1900 || parts[2] > 1900)
            if monthDay || dated {
                result.others.append(visible.piece(match.range))
                visible.blank(match.range)
            } else {
                for i in match.range where visible.scalars[i] == "/" { visible.scalars[i] = "、" }
            }
        }
    }

    private static func units(_ visible: inout Buffer, result: inout Result) {
        slashes(&visible, result: &result)
        for pattern in otherPatterns {
            for match in matches(pattern, visible) {
                result.others.append(visible.piece(match.range).trimmingCharacters(in: .whitespaces))
                visible.blank(match.range)
            }
        }
    }

    /// 「1、…」「2、…」连着数的几行（或一行里接着列的）是列表序号。要两个以上、一个接一个；后面是单个编号的
    /// （「1、12⏎2、35」）还要从 1 数起 —— 「12、35⏎13、40」是四张照片。后面是好几个小数字的（「1、3、5⏎2、4、6」）不算。
    private static func sequence(_ clean: inout [Buffer], _ visible: inout [Buffer], session: Session, result: inout Result) {
        struct Candidate {
            let line: Int
            let range: Range<Int>
            let number: Int
            /// 后面跟的是名字；false = 跟的是单个编号。
            let named: Bool
            let inline: Bool
        }
        var found: [Candidate] = []
        /// 序号后面那一截：有名字 = true，只有一个编号 = false，别的 = nil。
        func rest(_ text: String) -> Bool? {
            let tokens = ClientReply.tokens(text)
            if tokens.contains(where: { session.isPhoto($0) || session.looksLikeFile($0) }) { return true }
            let numbers = tokens.filter { $0.allSatisfy { $0.isASCII && ($0.isNumber || $0 == "-") }
                && $0.contains(where: \.isNumber) }
            // 编号得打头：「1，修 2 处」里的 2 是要求里的字，前面的 1 是编号不是序号。
            return numbers.count == 1 && tokens.first?.hasPrefix(numbers[0]) == true ? false : nil
        }
        for index in visible.indices {
            let line = visible[index]
            var starts = Set<Int>()
            for lead in leadPatterns {
                guard let match = matches(lead.regex, line).first, let digits = match.groups[1],
                      let number = Int(line.piece(digits)) else { continue }
                let after = line.piece(match.range.upperBound..<line.scalars.count)
                guard let named = rest(after), named || !lead.namesOnly else { continue }
                found.append(Candidate(line: index, range: match.range, number: number, named: named, inline: false))
                starts.insert(digits.lowerBound)
                break
            }
            for match in matches(inlinePattern, line) {
                guard let digits = match.groups[1], !starts.contains(digits.lowerBound),
                      let number = Int(line.piece(digits)),
                      let token = ClientReply.tokens(line.piece(match.range.upperBound..<line.scalars.count)).first,
                      session.isPhoto(token) || session.looksLikeFile(token) else { continue }
                found.append(Candidate(line: index, range: match.range, number: number, named: true, inline: true))
            }
        }
        var start = 0
        while start < found.count {
            var end = start + 1
            while end < found.count && found[end].number == found[end - 1].number + 1 { end += 1 }
            let run = found[start..<end]
            if run.count >= 2 && (run.allSatisfy({ $0.named && !$0.inline }) || run.first?.number == 1) {
                for c in run {
                    result.markers.append(String(c.number))
                    clean[c.line].blank(c.range)
                    visible[c.line].blank(c.range)
                }
            }
            start = end
        }
    }
}
