import Foundation

nonisolated struct PixivImageResponseFailure: Error {
    let underlying: Error
}

nonisolated final class PixivURLSessionDataStream: @unchecked Sendable {
    enum Destination: Sendable {
        case memory(imageKey: String, progress: @Sendable (Int64, Int64?) -> Void)
        case file(PixivDownloadFileWriter, prepare: @Sendable (HTTPURLResponse) throws -> Void)
    }

    private let destination: Destination
    private let continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>
    private var response: HTTPURLResponse?
    private var failure: Error?
    private var data = Data()
    private var total: Int64?
    private var progressInterval = 64 * 1024
    private var reported = 0

    init(destination: Destination, continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
        self.destination = destination
        self.continuation = continuation
    }

    func receive(_ response: URLResponse) -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse else {
            failure = NetworkError.invalidResponse
            return .cancel
        }
        self.response = http
        switch destination {
        case let .memory(imageKey, progress):
            guard (200...299).contains(http.statusCode) else {
                failure = NetworkError.httpError(http.statusCode)
                return .cancel
            }
            let expected = http.expectedContentLength
            let rangeTotal = pixivContentRange(http.value(forHTTPHeaderField: "Content-Range"))?.total
            total = rangeTotal ?? (expected > 0 ? expected : nil)
            if let total {
                progressInterval = Int(max(1, min(Int64(64 * 1024), total / 20)))
            }
            if expected > 0 {
                data.reserveCapacity(Int(min(expected, 16 * 1024 * 1024)))
            }
            AppLog.network.debug(
                "image byte stream started imageKey=\(imageKey, privacy: .public) status=\(http.statusCode) expectedBytes=\(expected) rangeTotal=\(rangeTotal.map(String.init) ?? "unknown") totalBytes=\(total.map(String.init) ?? "unknown") progressIntervalBytes=\(progressInterval)"
            )
            progress(0, total)
        case let .file(_, prepare):
            do {
                try prepare(http)
            } catch {
                failure = error
                return .cancel
            }
        }
        return .allow
    }

    func receive(_ chunk: Data, for task: URLSessionDataTask) {
        guard failure == nil else { return }
        switch destination {
        case let .memory(_, progress):
            data.append(chunk)
            if data.count - reported >= progressInterval {
                reported = data.count
                progress(Int64(reported), total)
            }
        case let .file(writer, _):
            do {
                try writer.append(chunk)
            } catch {
                failure = error
                task.cancel()
            }
        }
    }

    func complete(error: Error?) {
        if let failure {
            continuation.resume(throwing: failure)
        } else if let error {
            if case .memory = destination, response == nil, (error as? URLError)?.code != .cancelled {
                continuation.resume(throwing: PixivImageResponseFailure(underlying: error))
            } else {
                continuation.resume(throwing: error)
            }
        } else if let response {
            if case let .memory(imageKey, progress) = destination {
                if data.count != reported {
                    progress(Int64(data.count), total)
                }
                AppLog.network.debug(
                    "image byte stream completed imageKey=\(imageKey, privacy: .public) receivedBytes=\(data.count) totalBytes=\(total.map(String.init) ?? "unknown")"
                )
            }
            continuation.resume(returning: (data, response))
        } else {
            continuation.resume(throwing: NetworkError.invalidResponse)
        }
    }
}
