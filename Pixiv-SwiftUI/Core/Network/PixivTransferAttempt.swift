import Foundation
import os.log

struct PixivTransferAttempt {
    struct Failure: Error {
        let underlying: Error
        let health: Bool?
        let tcp: Bool
        let beforeSend: Bool
    }

    private let target: PixivTransferDestination
    private let canReplay: Bool
    private let hasRange: Bool
    private let maxRetries: Int
    private var retries = 0
    private var restarted = false
    private(set) var forceTCP = false

    init(route: PixivTransferRoute, destination: PixivTransferDestination, maxRetries: Int) {
        self.maxRetries = maxRetries
        canReplay = pixivCanReplay(route.request)
        hasRange = route.request.value(forHTTPHeaderField: "Range") != nil
        target = destination
    }

    func makeBody(request: inout URLRequest) throws -> PixivTransferBody? {
        switch target {
        case .api:
            return nil
        case let .image(key, progress):
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            return PixivTransferBody(imageKey: key, progress: progress)
        case let .file(file):
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            return try file.prepare(request: &request)
        }
    }

    static func classify(_ error: Error, tcp: Bool) -> Failure {
        let beforeSend = error as? PixivBeforeSendFailure
        let underlying = beforeSend?.underlying ?? error
        let health: Bool?
        if underlying is PixivHTTPFailure {
            health = true
        } else if isRetryableNetworkError(underlying) {
            health = false
        } else {
            health = nil
        }
        return Failure(underlying: underlying, health: health, tcp: tcp, beforeSend: beforeSend != nil)
    }

    func shouldRetry(status: Int) -> Bool {
        canReplay && retries < maxRetries && isRetryableHTTPStatus(status)
    }

    mutating func recover(from error: Error, deadline: PixivRequestDeadline) async throws {
        let failure = error as? Failure
        let cause = failure?.underlying ?? error
        let response = (cause as? PixivHTTPFailure)?.response
        let rangeRejected: Bool
        if case NetworkError.rangeNotSupported = cause {
            rangeRejected = true
        } else {
            rangeRejected = response?.statusCode == 416
        }
        if rangeRejected, !hasRange, !restarted, case let .file(file) = target, try file.restartIfPartial() {
            restarted = true
            return
        }
        if let failure, !failure.tcp, failure.health == false, canReplay || failure.beforeSend {
            forceTCP = true
            AppLog.network.info("HTTP/1.1 TCP fallback started beforeSend=\(failure.beforeSend) remainingMs=\(Int(deadline.remainingTimeInterval * 1000))")
            return
        }
        if let response {
            guard shouldRetry(status: response.statusCode) else {
                throw NetworkError.httpError(response.statusCode)
            }
        } else {
            guard canReplay, retries < maxRetries, Self.isRetryableNetworkError(cause) else { throw cause }
        }
        let delay = downloadRetryDelay(retryCount: retries, retryAfterMilliseconds: response.flatMap(pixivRetryAfterMilliseconds))
        guard deadline.remainingTimeInterval * 1_000 > Double(delay) else { throw PixivDirectConnectionError.timedOut }
        retries += 1
        forceTCP = false
        AppLog.network.debug("请求将在 \(delay)ms 后自动重试 attempt=\(retries) status=\(response?.statusCode ?? -1)")
        try await Task.sleep(for: .milliseconds(delay))
    }

    private static func isRetryableNetworkError(_ error: Error) -> Bool {
        guard !(error is CancellationError) else {
            return false
        }

        if let directError = error as? PixivDirectConnectionError {
            return directError.isRetryable
        }

        guard let urlError = error as? URLError else {
            return false
        }

        switch urlError.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private func isRetryableHTTPStatus(_ statusCode: Int) -> Bool {
        switch statusCode {
        case 408, 429, 500, 502, 503, 504:
            return true
        default:
            return false
        }
    }

    private func downloadRetryDelay(retryCount: Int, retryAfterMilliseconds: Int? = nil) -> Int {
        if let retryAfterMilliseconds {
            return min(max(retryAfterMilliseconds, 0), 10_000)
        }

        let exponent = min(max(retryCount, 0), 5)
        let baseDelay = min(500 * (1 << exponent), 10_000)
        return Int(Double(baseDelay) * Double.random(in: 0.75...1.25))
    }
}
