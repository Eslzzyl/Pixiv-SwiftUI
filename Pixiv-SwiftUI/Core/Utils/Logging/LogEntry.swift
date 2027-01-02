import Foundation

nonisolated struct LogEntry: Sendable {
    let timestamp: Date
    let level: LogLevel
    let category: String
    let message: String
    let template: String
    let file: String
    let function: String
    let line: Int
    let isMainThread: Bool
    let context: [String: String]

    var storedMessage: String {
        let summary = template.singleLogLine.replacingOccurrences(of: "\t", with: " ")
        return template == message ? summary : "\(summary)\t\(message.singleLogLine)"
    }
}

extension String {
    nonisolated var singleLogLine: String {
        guard rangeOfCharacter(from: .newlines) != nil else { return self }
        return components(separatedBy: .newlines).joined(separator: " ")
    }
}
