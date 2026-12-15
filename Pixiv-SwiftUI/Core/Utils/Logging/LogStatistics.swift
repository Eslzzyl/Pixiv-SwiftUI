import Foundation

nonisolated struct LogStatistics: Sendable {
    let sessionID: String
    let sessionStartedAt: Date
    let minimumLevel: LogLevel
    let fileCount: Int
    let totalBytes: Int64
    let oldestLogDate: Date?
    let newestLogDate: Date?
    let previousSessionUnclean: Bool
    let previousSessionID: String?
    let logDirectoryPath: String
}
