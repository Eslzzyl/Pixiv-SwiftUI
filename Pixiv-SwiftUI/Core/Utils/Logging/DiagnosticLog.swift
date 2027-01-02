import Foundation

nonisolated enum DiagnosticsPrivacy: String, Codable, Sendable {
    case publicIssue
    case detailed
}

nonisolated struct DiagnosticLog {
    struct File {
        static let prefix = "session-v2-"
        let content: String
        let hasTemplates: Bool

        init(url: URL) throws {
            content = try String(contentsOf: url, encoding: .utf8)
            hasTemplates = url.lastPathComponent.hasPrefix(Self.prefix)
        }
    }

    private static let record = try? NSRegularExpression(
        pattern: #"^([0-9T:.+Z-]+) \[([A-Z]+)\] \[([a-zA-Z0-9]+)\] \[session=([a-f0-9]{8})\]( \[[^\]]*\])? ([\w.+-]+\.swift:\d+)( \[main\])? (.*)$"#
    )

    let privacy: DiagnosticsPrivacy
    private var errors: [String: ErrorSummary] = [:]

    init(privacy: DiagnosticsPrivacy) {
        self.privacy = privacy
    }

    var errorSummary: [ErrorSummary] {
        errors.values.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.lastSeen > rhs.lastSeen
        }
    }

    mutating func render(_ file: File) -> String {
        var output = ""
        for record in file.content.split(whereSeparator: \.isNewline) {
            let line = String(record)
            guard let match = Self.record?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let level = LogLevel(rawValue: Self.capture(2, of: match, in: line)) else { continue }
            let timestamp = Self.capture(1, of: match, in: line)
            let category = Self.capture(3, of: match, in: line)
            let session = Self.capture(4, of: match, in: line)
            let source = Self.capture(6, of: match, in: line) + Self.capture(7, of: match, in: line)
            let body = Self.capture(8, of: match, in: line)
            let message = self.message(body, hasTemplates: file.hasTemplates)
            output += "\(timestamp) [\(level.rawValue)] [\(category)] [session=\(session)]"
            if self.privacy == .detailed {
                output += Self.capture(5, of: match, in: line).redactingSensitiveValues()
            }
            output += " \(source) \(message)\n"
            if level >= .warning {
                self.recordError(timestamp, level: level, category: category, message: "\(source) \(message)")
            }
        }
        return output
    }

    private static func capture(_ index: Int, of match: NSTextCheckingResult, in line: String) -> String {
        guard let range = Range(match.range(at: index), in: line) else { return "" }
        return String(line[range])
    }

    private func message(_ body: String, hasTemplates: Bool) -> String {
        switch privacy {
        case .publicIssue:
            guard hasTemplates else { return "[redacted]" }
            return String(body.prefix { $0 != "\t" }).redactingSensitiveValues()
        case .detailed:
            let detail = hasTemplates ? body.firstIndex(of: "\t").map { String(body[body.index(after: $0)...]) } : nil
            return (detail ?? body).redactingSensitiveValues()
                .replacingOccurrences(of: NSHomeDirectory(), with: "~")
        }
    }

    private mutating func recordError(_ timestamp: String, level: LogLevel, category: String, message: String) {
        let key = "\(category)|\(level.rawValue)"
        if var item = errors[key] {
            item.count += 1
            item.lastSeen = timestamp
            item.lastMessage = message
            errors[key] = item
        } else {
            errors[key] = ErrorSummary(
                category: category, level: level.rawValue, count: 1,
                firstSeen: timestamp, lastSeen: timestamp, lastMessage: message
            )
        }
    }

    struct ErrorSummary: Encodable {
        let category: String
        let level: String
        var count: Int
        let firstSeen: String
        var lastSeen: String
        var lastMessage: String
    }
}
