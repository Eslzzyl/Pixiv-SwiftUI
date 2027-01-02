import Foundation
import ZIPFoundation

nonisolated enum DiagnosticsExportError: LocalizedError {
    case archiveFailed(String)

    var errorDescription: String? {
        switch self {
        case .archiveFailed(let message):
            return String(localized: "创建诊断包失败: \(message)")
        }
    }
}

@MainActor
final class DiagnosticsExportService {
    static let shared = DiagnosticsExportService()

    private init() {}

    func exportDiagnostics(privacy: DiagnosticsPrivacy) async throws -> URL {
        let environment = DiagnosticsEnvironment(
            appVersion: DeviceInfo.appVersion,
            buildNumber: DeviceInfo.buildNumber,
            osVersion: DeviceInfo.osVersion,
            deviceModel: DeviceInfo.deviceModel,
            locale: DeviceInfo.localeIdentifier,
            networkMode: NetworkModeStore.shared.currentMode.rawValue,
            persistentStoreAvailable: DataContainer.shared.isPersistent
        )
        return try await Self.export(privacy: privacy, environment: environment)
    }

    @concurrent
    private static func export(privacy: DiagnosticsPrivacy, environment: DiagnosticsEnvironment) async throws -> URL {
        let store = LogStore.shared
        store.flush()
        let archive = DiagnosticsArchive(privacy: privacy, environment: environment, stats: store.statistics())
        do {
            return try archive.write(logFiles: store.logsForExport(), reports: CrashReportExportService.shared.reportsForExport())
        } catch {
            throw DiagnosticsExportError.archiveFailed(error.localizedDescription)
        }
    }
}

nonisolated struct DiagnosticsEnvironment: Encodable, Sendable {
    let appVersion: String
    let buildNumber: String
    let osVersion: String
    let deviceModel: String
    let locale: String
    let networkMode: String
    let persistentStoreAvailable: Bool
}

nonisolated struct DiagnosticsArchive {
    let privacy: DiagnosticsPrivacy
    let environment: DiagnosticsEnvironment
    let stats: LogStatistics

    func write(logFiles: [DiagnosticLog.File], reports: [CrashReport]) throws -> URL {
        let manager = FileManager.default
        let url = manager.temporaryDirectory.appendingPathComponent(
            "pixiv_diagnostics_\(environment.appVersion)_\(privacy.rawValue)_\(UUID().uuidString.prefix(8)).zip"
        )
        do {
            let archive = try Archive(url: url, accessMode: .create)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            var log = DiagnosticLog(privacy: privacy)
            for (index, file) in logFiles.enumerated() {
                let text = log.render(file)
                try add(Data(text.utf8), path: "logs/session-\(index + 1).log", to: archive)
            }
            for (index, report) in reports.enumerated() {
                try add(encoder.encode(report), path: "crash/report-\(index + 1).json", to: archive)
            }
            let manifest = Manifest(
                header: ExportHeader(version: 2, type: .diagnostics, exportedAt: Date()),
                data: Payload(
                    privacy: privacy,
                    environment: environment,
                    logging: Logging(
                        sessionID: stats.sessionID,
                        sessionStartedAt: stats.sessionStartedAt,
                        minimumLevel: stats.minimumLevel.rawValue,
                        fileCount: logFiles.count,
                        totalBytes: stats.totalBytes,
                        oldestLogDate: stats.oldestLogDate,
                        newestLogDate: stats.newestLogDate
                    ),
                    previousSession: PreviousSession(unclean: stats.previousSessionUnclean, sessionID: stats.previousSessionID),
                    errorSummary: log.errorSummary
                )
            )
            try add(encoder.encode(manifest), path: "diagnostics.json", to: archive)
            return url
        } catch {
            try? manager.removeItem(at: url)
            throw error
        }
    }

    private func add(_ data: Data, path: String, to archive: Archive) throws {
        try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            return data.subdata(in: start..<min(start + size, data.count))
        }
    }

    private struct Manifest: Encodable {
        let header: ExportHeader
        let data: Payload
    }

    private struct Payload: Encodable {
        let privacy: DiagnosticsPrivacy
        let environment: DiagnosticsEnvironment
        let logging: Logging
        let previousSession: PreviousSession
        let errorSummary: [DiagnosticLog.ErrorSummary]
    }

    private struct Logging: Encodable {
        let sessionID: String
        let sessionStartedAt: Date
        let minimumLevel: String
        let fileCount: Int
        let totalBytes: Int64
        let oldestLogDate: Date?
        let newestLogDate: Date?
    }

    private struct PreviousSession: Encodable {
        let unclean: Bool
        let sessionID: String?
    }
}
