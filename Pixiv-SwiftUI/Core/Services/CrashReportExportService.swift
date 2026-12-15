import Foundation

private nonisolated func pixivUncaughtExceptionHandler(_ exception: NSException) {
    CrashReportExportService.shared.handleException(exception)
}

private nonisolated func pixivSignalHandler(_ signalNumber: Int32) {
    CrashReportExportService.shared.handleSignal(signalNumber)
    signal(signalNumber, SIG_DFL)
    raise(signalNumber)
}

nonisolated final class CrashReportExportService: @unchecked Sendable {
    static let shared = CrashReportExportService()

    private let fileManager = FileManager.default
    private var installed = false

    private init() {}

    func install() {
        guard !installed else { return }
        installed = true
        NSSetUncaughtExceptionHandler(pixivUncaughtExceptionHandler)
        signal(SIGABRT, pixivSignalHandler)
        signal(SIGSEGV, pixivSignalHandler)
        signal(SIGBUS, pixivSignalHandler)
        signal(SIGILL, pixivSignalHandler)
        signal(SIGFPE, pixivSignalHandler)
        signal(SIGTRAP, pixivSignalHandler)
    }

    func crashReportsDirectory() -> URL {
        let supportDir = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let crashDir = supportDir.appendingPathComponent("CrashReports", isDirectory: true)
        try? fileManager.createDirectory(at: crashDir, withIntermediateDirectories: true)
        return crashDir
    }

    func hasCrashReports() -> Bool {
        let files = (try? fileManager.contentsOfDirectory(
            at: crashReportsDirectory(),
            includingPropertiesForKeys: nil
        )) ?? []
        return !files.isEmpty
    }

    func handleException(_ exception: NSException) {
        let stack = exception.callStackSymbols.joined(separator: "\n")
        let report = makeReport(
            crashType: .uncaughtException,
            exception: ExceptionInfo(
                name: exception.name.rawValue,
                reason: exception.reason ?? "",
                callStack: exception.callStackSymbols
            ),
            signal: nil,
            stackTrace: stack
        )
        write(report)
    }

    func handleSignal(_ signalNumber: Int32) {
        let stack = Thread.callStackSymbols.joined(separator: "\n")
        let report = makeReport(
            crashType: .signal,
            exception: nil,
            signal: SignalInfo(
                signal: signalNumber,
                signalName: signalName(signalNumber),
                address: nil
            ),
            stackTrace: stack
        )
        write(report)
    }

    private func makeReport(
        crashType: CrashType,
        exception: ExceptionInfo?,
        signal: SignalInfo?,
        stackTrace: String
    ) -> CrashReport {
        let timestamp = Date()
        let appState = makeAppState()
        return CrashReport(
            header: ExportHeader(version: 1, type: .crashReport, exportedAt: timestamp),
            data: CrashReportData(
                crashType: crashType,
                timestamp: timestamp,
                appVersion: DeviceInfo.appVersion,
                buildNumber: DeviceInfo.buildNumber,
                osVersion: DeviceInfo.osVersion,
                deviceModel: DeviceInfo.deviceModel,
                exception: exception,
                signal: signal,
                stackTrace: stackTrace,
                threadInfo: ThreadInfo(
                    threadNumber: Thread.current.hashValue,
                    threadName: Thread.current.name,
                    isMain: Thread.isMainThread
                ),
                appState: appState,
                logs: LogStore.shared.recentLines(limit: 500).joined(separator: "\n")
            )
        )
    }

    private func makeAppState() -> AppStateInfo {
        var isLoggedIn = false
        var userId: String?
        if Thread.isMainThread {
            isLoggedIn = MainActor.assumeIsolated { AccountStore.shared.isLoggedIn }
            userId = MainActor.assumeIsolated { AccountStore.shared.currentUserId }
        }
        return AppStateInfo(
            isLoggedIn: isLoggedIn,
            currentUserId: userId,
            memoryUsage: DeviceInfo.memoryUsage,
            cpuUsage: DeviceInfo.cpuUsage
        )
    }

    private func write(_ report: CrashReport) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(report) else { return }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let fileName = "crash_\(formatter.string(from: report.data.timestamp)).json"
        let url = crashReportsDirectory().appendingPathComponent(fileName)
        try? data.write(to: url, options: .atomic)
    }

    private func signalName(_ signalNumber: Int32) -> String {
        switch signalNumber {
        case SIGABRT: return "SIGABRT"
        case SIGSEGV: return "SIGSEGV"
        case SIGBUS: return "SIGBUS"
        case SIGILL: return "SIGILL"
        case SIGFPE: return "SIGFPE"
        case SIGTRAP: return "SIGTRAP"
        default: return "SIG\(signalNumber)"
        }
    }
}
