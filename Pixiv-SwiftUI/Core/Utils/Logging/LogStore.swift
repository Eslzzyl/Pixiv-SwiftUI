import Foundation
import os

nonisolated final class LogStore: @unchecked Sendable {
    static let shared = LogStore()

    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.pixiv.app.logging", qos: .utility)
    private let levelLock = OSAllocatedUnfairLock(initialState: LogLevel.debug)
    private let ringLock = OSAllocatedUnfairLock(initialState: [String]())
    private let ringCapacity = 500

    let maxFileSize = 1_000_000
    let maxFileCount = 5

    let sessionID: String
    let sessionStartedAt: Date
    let logDirectory: URL
    let previousSessionID: String?
    let previousSessionUnclean: Bool

    private let sessionTimestamp: String
    private let activeMarkerURL: URL
    private var fileHandle: FileHandle?
    private var currentFileURL: URL
    private var currentFileSize: UInt64 = 0
    private var currentPart = 1
    private var isMarkerActive = false

    private init() {
        let supportDir = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let logsDir = supportDir.appendingPathComponent("Logs", isDirectory: true)
        try? fileManager.createDirectory(at: logsDir, withIntermediateDirectories: true)

        logDirectory = logsDir
        sessionStartedAt = Date()
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        sessionID = id

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        sessionTimestamp = formatter.string(from: sessionStartedAt)

        let markerURL = logsDir.appendingPathComponent("session.active")
        activeMarkerURL = markerURL
        if let data = try? Data(contentsOf: markerURL),
           let content = String(data: data, encoding: .utf8) {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            previousSessionUnclean = !trimmed.isEmpty
            previousSessionID = trimmed.isEmpty ? nil : trimmed
        } else {
            previousSessionUnclean = false
            previousSessionID = nil
        }

        currentFileURL = logsDir.appendingPathComponent("session-\(sessionTimestamp)-\(id).log")

        pruneOldFiles(keeping: maxFileCount - 1)
        writeMarker()
        openNewFile()
        writeHeader()
    }

    var minimumLevel: LogLevel {
        get { levelLock.withLock { $0 } }
        set { levelLock.withLock { $0 = newValue } }
    }

    func append(_ entry: LogEntry) {
        guard entry.level >= minimumLevel else { return }
        let line = format(entry).redactingSensitiveValues()
        appendToRing(line)
        queue.async { [self] in
            writeLine(line)
        }
    }

    func flush() {
        queue.sync {
            try? fileHandle?.synchronize()
        }
    }

    func recentLines(limit: Int = 200) -> [String] {
        ringLock.withLock { lines in
            Array(lines.suffix(max(0, limit)))
        }
    }

    func logFileURLs() -> [URL] {
        queue.sync {
            logFiles()
        }
    }

    func statistics() -> LogStatistics {
        queue.sync {
            let files = logFiles()
            var totalBytes: Int64 = 0
            var dates: [Date] = []
            for url in files {
                guard let attributes = try? fileManager.attributesOfItem(atPath: url.path(percentEncoded: false)) else { continue }
                totalBytes += (attributes[.size] as? NSNumber)?.int64Value ?? 0
                if let date = attributes[.modificationDate] as? Date {
                    dates.append(date)
                }
            }
            return LogStatistics(
                sessionID: sessionID,
                sessionStartedAt: sessionStartedAt,
                minimumLevel: minimumLevel,
                fileCount: files.count,
                totalBytes: totalBytes,
                oldestLogDate: dates.min(),
                newestLogDate: dates.max(),
                previousSessionUnclean: previousSessionUnclean,
                previousSessionID: previousSessionID,
                logDirectoryPath: logDirectory.path(percentEncoded: false)
            )
        }
    }

    func clearLogs() {
        ringLock.withLock { $0.removeAll() }
        queue.sync {
            closeFile()
            for url in logFiles() {
                try? fileManager.removeItem(at: url)
            }
            currentPart = 1
            openNewFile()
            writeHeader()
        }
    }

    func markSessionActive() {
        queue.sync {
            writeMarker()
        }
    }

    func markSessionSuspended() {
        queue.sync {
            removeMarker()
        }
    }

    private func format(_ entry: LogEntry) -> String {
        let timestamp = entry.timestamp.formatted(
            Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current)
        )
        let fileName = (entry.file as NSString).lastPathComponent
        var line = "\(timestamp) [\(entry.level.rawValue)] [\(entry.category)] [session=\(sessionID)]"
        if !entry.context.isEmpty {
            let context = entry.context.keys.sorted().map { "\($0)=\(entry.context[$0] ?? "")" }.joined(separator: " ")
            line += " [\(context)]"
        }
        line += " \(fileName):\(entry.line)"
        if entry.isMainThread {
            line += " [main]"
        }
        line += " \(entry.message)\n"
        return line
    }

    private func appendToRing(_ line: String) {
        ringLock.withLock { lines in
            lines.append(line)
            if lines.count > ringCapacity {
                lines.removeFirst(lines.count - ringCapacity)
            }
        }
    }

    private func writeLine(_ line: String) {
        let data = Data(line.utf8)
        if currentFileSize > 0, currentFileSize + UInt64(data.count) > UInt64(maxFileSize) {
            closeFile()
            currentPart += 1
            pruneOldFiles(keeping: maxFileCount - 1)
            openNewFile()
            writeHeader()
        }

        if fileHandle == nil {
            openNewFile()
            writeHeader()
        }

        do {
            try fileHandle?.write(contentsOf: data)
            currentFileSize += UInt64(data.count)
        } catch {
            closeFile()
            openNewFile()
            writeHeader()
            if let handle = fileHandle {
                try? handle.write(contentsOf: data)
                currentFileSize += UInt64(data.count)
            }
        }
    }

    private func writeHeader() {
        let header = "# session=\(sessionID) started=\(sessionStartedAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current))) app=\(DeviceInfo.appVersion)(\(DeviceInfo.buildNumber)) os=\(DeviceInfo.osVersion) device=\(DeviceInfo.deviceModel) locale=\(DeviceInfo.localeIdentifier)\n"
        let data = Data(header.utf8)
        try? fileHandle?.write(contentsOf: data)
        currentFileSize += UInt64(data.count)
    }

    private func openNewFile() {
        closeFile()
        let name: String
        if currentPart == 1 {
            name = "session-\(sessionTimestamp)-\(sessionID).log"
        } else {
            name = "session-\(sessionTimestamp)-\(sessionID)-part\(currentPart).log"
        }
        let url = logDirectory.appendingPathComponent(name)
        if !fileManager.fileExists(atPath: url.path(percentEncoded: false)) {
            _ = fileManager.createFile(atPath: url.path(percentEncoded: false), contents: nil)
        }
        currentFileURL = url
        fileHandle = try? FileHandle(forWritingTo: url)
        _ = try? fileHandle?.seekToEnd()
        if let attributes = try? fileManager.attributesOfItem(atPath: url.path(percentEncoded: false)),
           let size = attributes[.size] as? NSNumber {
            currentFileSize = size.uint64Value
        } else {
            currentFileSize = 0
        }
    }

    private func closeFile() {
        try? fileHandle?.close()
        fileHandle = nil
    }

    private func pruneOldFiles(keeping limit: Int) {
        let files = logFiles()
        guard files.count > limit else { return }
        for url in files.prefix(files.count - limit) {
            try? fileManager.removeItem(at: url)
        }
    }

    private func logFiles() -> [URL] {
        let urls = (try? fileManager.contentsOfDirectory(
            at: logDirectory,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls
            .filter { $0.lastPathComponent.hasPrefix("session-") && $0.pathExtension == "log" }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                if lhsDate != rhsDate { return lhsDate < rhsDate }
                return lhs.lastPathComponent < rhs.lastPathComponent
            }
    }

    private func writeMarker() {
        try? Data(sessionID.utf8).write(to: activeMarkerURL, options: .atomic)
        isMarkerActive = true
    }

    private func removeMarker() {
        try? fileManager.removeItem(at: activeMarkerURL)
        isMarkerActive = false
    }
}
