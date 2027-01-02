import Foundation
import MetricKit

nonisolated final class CrashReportExportService: NSObject, MXMetricManagerSubscriber, Sendable {
    static let shared = CrashReportExportService(directory: URL.applicationSupportDirectory.appendingPathComponent("CrashReports"))

    private static let retentionLimit = 20
    private static let registration: Void = MXMetricManager.shared.add(shared)
    private let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    func install() {
        _ = Self.registration
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            for diagnostic in payload.crashDiagnostics ?? [] {
                let report = CrashReport(
                    crashType: .crash,
                    timestamp: payload.timeStampEnd,
                    appVersion: diagnostic.applicationVersion,
                    buildNumber: diagnostic.metaData.applicationBuildVersion,
                    osVersion: diagnostic.metaData.osVersion,
                    deviceModel: diagnostic.metaData.deviceType,
                    signal: diagnostic.signal.map { CrashSignal(number: $0.int32Value) },
                    exception: CrashException(type: diagnostic.exceptionType?.intValue, code: diagnostic.exceptionCode?.uint64Value),
                    callStacks: Self.decodeCallStacks(diagnostic.callStackTree.jsonRepresentation())
                )
                do {
                    try persist(report)
                } catch {
                    AppLog.storage.error("Failed to save crash report: \(error, privacy: .private)")
                }
            }
        }
    }

    func reportsForExport() throws -> [CrashReport] {
        let files = try reportFileURLs()
        return Array(files.lazy.compactMap(Self.readReport).prefix(Self.retentionLimit))
    }

    private static func readReport(_ url: URL) -> CrashReport? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let report = try? decoder.decode(CrashReport.self, from: data) { return report }
        guard let legacy = try? decoder.decode(LegacyCrashFile.self, from: data),
              legacy.header.type == .crashReport, legacy.header.version == 1 else { return nil }
        return legacy.report
    }

    func persist(_ report: CrashReport) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let fileName = "crash_\(formatter.string(from: report.timestamp))_\(UUID().uuidString).json"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(report).write(to: directory.appendingPathComponent(fileName), options: .atomic)
        let files = try reportFileURLs()
        guard files.count > Self.retentionLimit else { return }
        let reports = files.lazy.filter { Self.readReport($0) != nil }
        for staleURL in reports.dropFirst(Self.retentionLimit) {
            try FileManager.default.removeItem(at: staleURL)
        }
    }

    private func reportFileURLs() throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("crash_") }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    static func decodeCallStacks(_ data: Data) -> [CrashCallStack] {
        (try? JSONDecoder().decode(MetricKitCallStackTree.self, from: data))?.callStacks ?? []
    }
}

private nonisolated struct MetricKitCallStackTree: Decodable {
    let callStacks: [CrashCallStack]
}

private nonisolated struct LegacyCrashFile: Decodable {
    let header: ExportHeader
    let data: Payload

    struct Payload: Decodable {
        let crashType: CrashType
        let timestamp: Date
        let appVersion: String
        let buildNumber: String
        let osVersion: String
        let deviceModel: String
        let signal: LegacySignal?
    }

    struct LegacySignal: Decodable {
        let signal: Int32
    }

    var report: CrashReport {
        CrashReport(
            crashType: data.crashType, timestamp: data.timestamp,
            appVersion: data.appVersion, buildNumber: data.buildNumber,
            osVersion: data.osVersion, deviceModel: data.deviceModel,
            signal: data.signal.map { CrashSignal(number: $0.signal) }, exception: nil, callStacks: []
        )
    }
}
