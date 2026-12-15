import Foundation

nonisolated struct LogEntry: Sendable {
    let timestamp: Date
    let level: LogLevel
    let category: String
    let message: String
    let file: String
    let function: String
    let line: Int
    let isMainThread: Bool
    let context: [String: String]
}
