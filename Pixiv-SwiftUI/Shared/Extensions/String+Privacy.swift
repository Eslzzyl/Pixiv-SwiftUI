import Foundation

nonisolated private enum SensitiveValueRedactor {
    private static let keys = #"access[_-]?token|refresh[_-]?token|csrf[_-]?token|device[_-]?token|phpsessid|yuid_b|p_ab_d_id|p_ab_id_2|p_ab_id|client[_-]?secret|code[_-]?verifier|password|passwd|api[_-]?key|secret|session[_-]?id|token"#
    private static let quoted = #""(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*'"#
    static let expression = try? NSRegularExpression(
        pattern: #"(?i)(\b(?:authorization|(?:set-)?cookie)["']?\h*[:=]\h*)(?:\#(quoted)|[^\r\n]+)|(\b(?:\#(keys))\b["']?\h*[:=]\h*|(?:^|(?<=[?&]))code=)(?:\#(quoted)|[^\s&;{},]+)|(\b(?:bearer|basic)\h+)[a-z0-9._~+/=-]+"#
    )
}

extension String {
    nonisolated func maskedMiddle(prefixLength: Int = 4, suffixLength: Int = 4) -> String {
        guard !isEmpty else { return self }

        let prefixLength = max(0, prefixLength)
        let suffixLength = max(0, suffixLength)
        guard count > prefixLength + suffixLength else {
            return String(repeating: "*", count: count)
        }

        return String(prefix(prefixLength)) + "**" + String(suffix(suffixLength))
    }

    nonisolated func redactingSensitiveValues() -> String {
        guard let regex = SensitiveValueRedactor.expression else { return "<redacted>" }
        let range = NSRange(startIndex..., in: self)
        let matches = regex.matches(in: self, range: range)
        guard !matches.isEmpty else { return self }
        let redacted = NSMutableString(string: self)
        for match in matches.reversed() {
            guard let group = (1...3).first(where: { match.range(at: $0).location != NSNotFound }) else { continue }
            let start = NSMaxRange(match.range(at: group))
            let valueRange = NSRange(location: start, length: NSMaxRange(match.range) - start)
            let quote = redacted.character(at: start)
            if valueRange.length >= 2, quote == 34 || quote == 39, redacted.character(at: NSMaxRange(valueRange) - 1) == quote {
                redacted.replaceCharacters(in: NSRange(location: start + 1, length: valueRange.length - 2), with: "<redacted>")
            } else {
                redacted.replaceCharacters(in: valueRange, with: "<redacted>")
            }
        }
        return redacted as String
    }
}
