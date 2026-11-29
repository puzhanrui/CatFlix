import Foundation

/// 日志脱敏：掩码敏感键的值，保留键名与订阅地址（换源排障必需）。
/// 所有对外导出内容统一经此处理（架构 §9 脱敏规则）。
enum LogRedactor {

    private struct Rule {
        let regex: NSRegularExpression
        /// 该正则中「值」所在的捕获组序号（其余组原样保留）。
        let valueGroup: Int
    }

    /// 三条互补模式；每条都把「值」放在明确的捕获组，其余组保留（键名/分隔符）。
    /// 1) 引号风格  "apikey" : "VALUE"   → 值组 2
    /// 2) URL query ?apikey=VALUE&       → 值组 2
    /// 3) 赋值风格  apikey: VALUE        → 值组 3
    private static let rules: [Rule] = {
        let defs: [(String, Int)] = [
            ("(\"?(?:apikey|api_key|token|cookie|authorization)\"?\\s*[:=]\\s*\")([^\"]*)(\")", 2),
            ("([?&](?:apikey|api_key|token|cookie|authorization)=)([^&\\s\"]+)", 2),
            ("\\b(apikey|api_key|token|cookie|authorization)([:=]\\s*)([^\\s,;]+)", 3)
        ]
        return defs.compactMap { pair in
            guard let regex = try? NSRegularExpression(pattern: pair.0, options: [.caseInsensitive]) else {
                return nil
            }
            return Rule(regex: regex, valueGroup: pair.1)
        }
    }()

    /// 对整段文本脱敏。
    static func redact(_ text: String) -> String {
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        var valueRanges: [NSRange] = []

        for rule in rules {
            let matches = rule.regex.matches(in: text, options: [], range: fullRange)
            for match in matches {
                let range = match.range(at: rule.valueGroup)
                guard range.location != NSNotFound, range.length > 0 else { continue }
                valueRanges.append(range)
            }
        }
        guard !valueRanges.isEmpty else { return text }

        // 从后往前替换，避免前面的替换改变后面 range 的位置；跳过重叠区间。
        valueRanges.sort { $0.location > $1.location }
        let mutable = NSMutableString(string: text)
        var replacedFrom = Int.max
        for range in valueRanges {
            let end = range.location + range.length
            guard end <= replacedFrom else { continue }
            mutable.replaceCharacters(in: range, with: "****")
            replacedFrom = range.location
        }
        return mutable as String
    }

    /// 对单行做「键=值」掩码（供结构化导出逐行调用）。
    static func maskKeyValue(_ line: String) -> String {
        redact(line)
    }
}
