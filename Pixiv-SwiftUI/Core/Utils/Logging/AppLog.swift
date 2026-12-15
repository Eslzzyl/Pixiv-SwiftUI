import Foundation
import os

nonisolated struct AppLog: Sendable {
    let category: String
    private let osLogger: os.Logger

    init(_ category: String) {
        self.category = category
        self.osLogger = os.Logger(subsystem: "com.pixiv.app", category: category)
    }

    static let network = AppLog("Network")
    static let auth = AppLog("Auth")
    static let token = AppLog("Token")
    static let cache = AppLog("Cache")
    static let database = AppLog("Database")
    static let storage = AppLog("Storage")
    // swiftlint:disable:next identifier_name
    static let ui = AppLog("UI")
    static let download = AppLog("Download")
    static let ugoira = AppLog("Ugoira")
    static let novel = AppLog("Novel")
    static let bookmark = AppLog("Bookmark")
    static let search = AppLog("Search")
    static let illust = AppLog("Illust")
    static let user = AppLog("User")
    static let manga = AppLog("Manga")
    static let updates = AppLog("Updates")
    static let settings = AppLog("Settings")
    static let menu = AppLog("Menu")
    static let spotlight = AppLog("Spotlight")
    static let tagTranslation = AppLog("TagTranslation")
    static let updater = AppLog("Updater")
    static let general = AppLog("General")

    func debug(_ message: AppLogMessage, file: String = #fileID, function: String = #function, line: Int = #line) {
        log(.debug, message, file: file, function: function, line: line)
    }

    func info(_ message: AppLogMessage, file: String = #fileID, function: String = #function, line: Int = #line) {
        log(.info, message, file: file, function: function, line: line)
    }

    func notice(_ message: AppLogMessage, file: String = #fileID, function: String = #function, line: Int = #line) {
        log(.notice, message, file: file, function: function, line: line)
    }

    func warning(_ message: AppLogMessage, file: String = #fileID, function: String = #function, line: Int = #line) {
        log(.warning, message, file: file, function: function, line: line)
    }

    func error(_ message: AppLogMessage, file: String = #fileID, function: String = #function, line: Int = #line) {
        log(.error, message, file: file, function: function, line: line)
    }

    func fault(_ message: AppLogMessage, file: String = #fileID, function: String = #function, line: Int = #line) {
        log(.fault, message, file: file, function: function, line: line)
    }

    private func log(
        _ level: LogLevel,
        _ message: AppLogMessage,
        file: String,
        function: String,
        line: Int
    ) {
        guard level >= LogStore.shared.minimumLevel else { return }
        let text = message.text.redactingSensitiveValues()
        switch level {
        case .debug:
            osLogger.debug("\(text, privacy: .public)")
        case .info:
            osLogger.info("\(text, privacy: .public)")
        case .notice:
            osLogger.notice("\(text, privacy: .public)")
        case .warning:
            osLogger.warning("\(text, privacy: .public)")
        case .error:
            osLogger.error("\(text, privacy: .public)")
        case .fault:
            osLogger.fault("\(text, privacy: .public)")
        }
        LogStore.shared.append(
            LogEntry(
                timestamp: Date(),
                level: level,
                category: category,
                message: text,
                file: file,
                function: function,
                line: line,
                isMainThread: Thread.isMainThread,
                context: LogContext.values
            )
        )
    }
}
