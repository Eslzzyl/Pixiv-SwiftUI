import Foundation

nonisolated final class PixivAttemptTimer: @unchecked Sendable {
    private let timer: DispatchSourceTimer
    private let start = DispatchTime.now()
    private let limit: DispatchTime
    private let headerLimit: DispatchTime
    private var connected: DispatchTime?
    private var firstByte: DispatchTime?

    init(
        queue: DispatchQueue,
        timeout: TimeInterval,
        handshakeTimeout: TimeInterval,
        headerLimit: DispatchTime,
        onTimeout: @escaping @Sendable () -> Void
    ) {
        limit = start + timeout
        self.headerLimit = min(headerLimit, limit)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler(handler: onTimeout)
        timer.schedule(deadline: min(start + handshakeTimeout, self.headerLimit))
        timer.activate()
    }

    func ready() {
        connected = .now()
        timer.schedule(deadline: headerLimit)
    }

    func received(headersComplete: Bool) {
        let now = DispatchTime.now()
        if firstByte == nil { firstByte = now }
        if headersComplete { timer.schedule(deadline: min(now + 15, limit)) }
    }

    func cancel() {
        timer.cancel()
    }

    var latency: TimeInterval? {
        firstByte.map { TimeInterval($0.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000 }
    }

    var summary: String {
        guard let connected, let firstByte else { return "timing=unavailable" }
        let connect = (connected.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        let wait = (firstByte.uptimeNanoseconds - connected.uptimeNanoseconds) / 1_000_000
        let transfer = (DispatchTime.now().uptimeNanoseconds - firstByte.uptimeNanoseconds) / 1_000_000
        return "connectMs=\(connect) ttfbMs=\(wait) transferMs=\(transfer)"
    }
}
