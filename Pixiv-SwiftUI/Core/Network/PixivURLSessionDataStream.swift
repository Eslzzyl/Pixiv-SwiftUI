import Foundation

nonisolated final class PixivURLSessionDataStream: @unchecked Sendable {
    private let body: PixivTransferBody
    private let continuation: CheckedContinuation<HTTPURLResponse, Error>
    private var response: HTTPURLResponse?
    private var failure: Error?

    init(body: PixivTransferBody, continuation: CheckedContinuation<HTTPURLResponse, Error>) {
        self.body = body
        self.continuation = continuation
    }

    func receive(_ response: URLResponse) -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse else {
            failure = NetworkError.invalidResponse
            return .cancel
        }
        do {
            try body.receive(http)
            self.response = http
            return .allow
        } catch {
            failure = error
            return .cancel
        }
    }

    func receive(_ chunk: Data, for task: URLSessionDataTask) {
        guard failure == nil else { return }
        do {
            try body.append(chunk)
        } catch {
            failure = error
            task.cancel()
        }
    }

    func complete(error: Error?) {
        if let error = failure ?? error {
            continuation.resume(throwing: error)
        } else if let response {
            continuation.resume(returning: response)
        } else {
            continuation.resume(throwing: NetworkError.invalidResponse)
        }
    }
}
