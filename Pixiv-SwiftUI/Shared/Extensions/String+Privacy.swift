import Foundation

nonisolated private enum SensitiveValueRedactor {
    static let keyValueRegex = try? NSRegularExpression(
        pattern: #"(?i)(\b(?:access_token|refresh_token|csrf_token|phpsessid|yuid_b|p_ab_d_id|p_ab_id_2|p_ab_id|authorization|cookie|token)\b\s*[:=]\s*(?:bearer\s+)?)(["']?)([^"',;&\s}]+)"#
    )

    static let headerRegex = try? NSRegularExpression(
        pattern: #"(?i)\b((?:set-)?cookie|authorization)\s*:\s*([^\n]+)"#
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
        var result = self
        if let regex = SensitiveValueRedactor.headerRegex {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            if !matches.isEmpty {
                let redacted = NSMutableString(string: result)
                for match in matches.reversed() {
                    let valueRange = match.range(at: 2)
                    let value = (result as NSString).substring(with: valueRange)
                    redacted.replaceCharacters(in: valueRange, with: value.maskedMiddle())
                }
                result = redacted as String
            }
        }
        guard let regex = SensitiveValueRedactor.keyValueRegex else {
            return result
        }
        let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
        guard !matches.isEmpty else { return result }

        let redacted = NSMutableString(string: result)
        for match in matches.reversed() {
            let valueRange = match.range(at: 3)
            let value = (result as NSString).substring(with: valueRange)
            redacted.replaceCharacters(in: valueRange, with: value.maskedMiddle())
        }
        return redacted as String
    }
}
