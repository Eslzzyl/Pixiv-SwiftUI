import Foundation
import ZIPFoundation

nonisolated enum DiagnosticsExportError: LocalizedError {
    case archiveFailed(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .archiveFailed(let message):
            return String(localized: "创建诊断包失败: \(message)")
        case .writeFailed(let message):
            return String(localized: "写入诊断文件失败: \(message)")
        }
    }
}

@MainActor
final class DiagnosticsExportService {
    static let shared = DiagnosticsExportService()

    private let fileManager = FileManager.default

    private init() {}

    func exportDiagnostics() async throws -> URL {
        LogStore.shared.flush()
        let stats = LogStore.shared.statistics()
        let logFiles = LogStore.shared.logFileURLs()

        let stagingDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("pixiv_diagnostics_\(UUID().uuidString)", isDirectory: true)
        try? fileManager.removeItem(at: stagingDirectory)
        do {
            try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        } catch {
            throw DiagnosticsExportError.writeFailed(error.localizedDescription)
        }
        defer { try? fileManager.removeItem(at: stagingDirectory) }

        let logsDirectory = stagingDirectory.appendingPathComponent("logs", isDirectory: true)
        try? fileManager.createDirectory(at: logsDirectory, withIntermediateDirectories: true)

        var allLines: [String] = []
        for fileURL in logFiles {
            guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
            let redactedLines = content
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).redactingSensitiveValues() }
            let destination = logsDirectory.appendingPathComponent(fileURL.lastPathComponent)
            try? redactedLines.joined(separator: "\n").write(to: destination, atomically: true, encoding: .utf8)
            allLines.append(contentsOf: redactedLines)
        }

        if CrashReportExportService.shared.hasCrashReports() {
            let crashSourceDirectory = CrashReportExportService.shared.crashReportsDirectory()
            let crashDestination = stagingDirectory.appendingPathComponent("crash", isDirectory: true)
            try? fileManager.createDirectory(at: crashDestination, withIntermediateDirectories: true)
            let crashFiles = (try? fileManager.contentsOfDirectory(
                at: crashSourceDirectory,
                includingPropertiesForKeys: nil
            )) ?? []
            for fileURL in crashFiles {
                let destination = crashDestination.appendingPathComponent(fileURL.lastPathComponent)
                try? fileManager.copyItem(at: fileURL, to: destination)
            }
        }

        let diagnostics = makeDiagnostics(stats: stats, lines: allLines)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(diagnostics)
            try data.write(to: stagingDirectory.appendingPathComponent("diagnostics.json"), options: .atomic)
        } catch {
            throw DiagnosticsExportError.writeFailed(error.localizedDescription)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let archiveURL = fileManager.temporaryDirectory
            .appendingPathComponent("pixiv_diagnostics_\(DeviceInfo.appVersion)_\(formatter.string(from: Date())).zip")
        try? fileManager.removeItem(at: archiveURL)

        let archive: Archive
        do {
            archive = try Archive(url: archiveURL, accessMode: .create)
        } catch {
            throw DiagnosticsExportError.archiveFailed(error.localizedDescription)
        }

        var files: [URL] = []
        if let enumerator = fileManager.enumerator(
            at: stagingDirectory,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) {
            while let url = enumerator.nextObject() as? URL {
                let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if !isDirectory {
                    files.append(url)
                }
            }
        }
        files.sort { $0.path < $1.path }

        let baseComponents = stagingDirectory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        for url in files {
            guard let data = try? Data(contentsOf: url) else { continue }
            let fileComponents = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard fileComponents.count > baseComponents.count else { continue }
            let relativePath = fileComponents.dropFirst(baseComponents.count).joined(separator: "/")
            let size = Int64(data.count)
            do {
                try archive.addEntry(
                    with: relativePath,
                    type: .file,
                    uncompressedSize: size,
                    compressionMethod: .deflate
                ) { position, chunkSize in
                    let start = Int(position)
                    return data.subdata(in: start..<(start + chunkSize))
                }
            } catch {
                throw DiagnosticsExportError.archiveFailed(error.localizedDescription)
            }
        }

        return archiveURL
    }

    private func makeDiagnostics(stats: LogStatistics, lines: [String]) -> DiagnosticsExport {
        let accountStore = AccountStore.shared
        let environment = DiagnosticsEnvironment(
            appVersion: DeviceInfo.appVersion,
            buildNumber: DeviceInfo.buildNumber,
            osVersion: DeviceInfo.osVersion,
            deviceModel: DeviceInfo.deviceModel,
            locale: DeviceInfo.localeIdentifier,
            networkMode: NetworkModeStore.shared.currentMode.rawValue,
            isLoggedIn: accountStore.isLoggedIn,
            maskedUserId: accountStore.isLoggedIn
                ? accountStore.currentUserId.maskedMiddle(prefixLength: 2, suffixLength: 2)
                : nil,
            persistentStoreAvailable: DataContainer.shared.isPersistent,
            persistenceError: DataContainer.shared.persistenceErrorDescription
        )
        let logging = DiagnosticsLogging(
            sessionID: stats.sessionID,
            sessionStartedAt: stats.sessionStartedAt,
            minimumLevel: stats.minimumLevel.rawValue,
            fileCount: stats.fileCount,
            totalBytes: stats.totalBytes,
            oldestLogDate: stats.oldestLogDate,
            newestLogDate: stats.newestLogDate,
            logDirectory: stats.logDirectoryPath
        )
        let previousSession = DiagnosticsPreviousSession(
            unclean: stats.previousSessionUnclean,
            sessionID: stats.previousSessionID
        )
        return DiagnosticsExport(
            header: ExportHeader(version: 1, type: .diagnostics, exportedAt: Date()),
            data: DiagnosticsData(
                environment: environment,
                logging: logging,
                previousSession: previousSession,
                errorSummary: summarizeErrors(in: lines)
            )
        )
    }

    private func summarizeErrors(in lines: [String]) -> [DiagnosticsErrorSummaryItem] {
        let pattern = #"^(\S+) \[([A-Z]+)\] \[([^\]]+)\] \[session=[^\]]+\](?: \[[^\]]+\])* \S+:\d+(?: \[main\])? (.*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        struct Aggregate {
            let category: String
            let level: String
            var count: Int
            let firstSeen: String
            var lastSeen: String
            var lastMessage: String
        }

        var aggregates: [String: Aggregate] = [:]
        for line in lines {
            let fullRange = NSRange(line.startIndex..., in: line)
            guard let match = regex.firstMatch(in: line, range: fullRange) else { continue }

            func group(_ index: Int) -> String {
                guard let range = Range(match.range(at: index), in: line) else { return "" }
                return String(line[range])
            }

            let level = group(2)
            guard level == LogLevel.error.rawValue
                || level == LogLevel.fault.rawValue
                || level == LogLevel.warning.rawValue else { continue }

            let timestamp = group(1)
            let category = group(3)
            let message = group(4)
            let key = "\(category)|\(level)"

            if var existing = aggregates[key] {
                existing.count += 1
                existing.lastSeen = timestamp
                existing.lastMessage = message
                aggregates[key] = existing
            } else {
                aggregates[key] = Aggregate(
                    category: category,
                    level: level,
                    count: 1,
                    firstSeen: timestamp,
                    lastSeen: timestamp,
                    lastMessage: message
                )
            }
        }

        return aggregates.values
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.lastSeen > rhs.lastSeen
            }
            .map {
                DiagnosticsErrorSummaryItem(
                    category: $0.category,
                    level: $0.level,
                    count: $0.count,
                    firstSeen: $0.firstSeen,
                    lastSeen: $0.lastSeen,
                    lastMessage: $0.lastMessage
                )
            }
    }
}

private struct DiagnosticsExport: Codable {
    let header: ExportHeader
    let data: DiagnosticsData
}

private struct DiagnosticsData: Codable {
    let environment: DiagnosticsEnvironment
    let logging: DiagnosticsLogging
    let previousSession: DiagnosticsPreviousSession
    let errorSummary: [DiagnosticsErrorSummaryItem]
}

private struct DiagnosticsEnvironment: Codable {
    let appVersion: String
    let buildNumber: String
    let osVersion: String
    let deviceModel: String
    let locale: String
    let networkMode: String
    let isLoggedIn: Bool
    let maskedUserId: String?
    let persistentStoreAvailable: Bool
    let persistenceError: String?
}

private struct DiagnosticsLogging: Codable {
    let sessionID: String
    let sessionStartedAt: Date
    let minimumLevel: String
    let fileCount: Int
    let totalBytes: Int64
    let oldestLogDate: Date?
    let newestLogDate: Date?
    let logDirectory: String
}

private struct DiagnosticsPreviousSession: Codable {
    let unclean: Bool
    let sessionID: String?
}

private struct DiagnosticsErrorSummaryItem: Codable {
    let category: String
    let level: String
    let count: Int
    let firstSeen: String
    let lastSeen: String
    let lastMessage: String
}
