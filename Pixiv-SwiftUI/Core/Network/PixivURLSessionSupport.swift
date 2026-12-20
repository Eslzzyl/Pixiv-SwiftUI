import Foundation
import os

nonisolated final class PixivURLSessionDelegate: NSObject, URLSessionDataDelegate {
    private let streams = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: PixivURLSessionDataStream]())

    @MainActor
    func stream(
        session: URLSession,
        request: URLRequest,
        body: PixivTransferBody
    ) async throws -> HTTPURLResponse {
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        let key = ObjectIdentifier(task)
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let stream = PixivURLSessionDataStream(body: body, continuation: continuation)
                streams.withLock { $0[key] = stream }
                if Task.isCancelled {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            if self.streams.withLock({ $0[key] != nil }) { task.cancel() }
        }
        try Task.checkCancellation()
        return response
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let stream = streams.withLock { $0[ObjectIdentifier(dataTask)] }
        completionHandler(stream?.receive(response) ?? .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let stream = streams.withLock { $0[ObjectIdentifier(dataTask)] }
        stream?.receive(data, for: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let stream = streams.withLock { $0.removeValue(forKey: ObjectIdentifier(task)) }
        stream?.complete(error: error)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        guard let requestURL = task.originalRequest?.url,
              let host = requestURL.host else {
            return
        }

        let protocols = metrics.transactionMetrics.compactMap(\.networkProtocolName)
        let protocolDescription = protocols.isEmpty ? "unavailable" : protocols.joined(separator: ",")
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode ?? -1
        let didUseHTTP3 = protocols.contains("h3")
        let didUseProxy = metrics.transactionMetrics.contains(where: \.isProxyConnection)
        let responseBodyBytes = metrics.transactionMetrics.reduce(Int64(0)) {
            $0 + $1.countOfResponseBodyBytesReceived
        }
        let durationMs = Int(metrics.taskInterval.duration * 1_000)
        func milliseconds(_ start: Date?, _ end: Date?) -> Int {
            guard let start, let end else { return -1 }
            return Int(end.timeIntervalSince(start) * 1_000)
        }
        let transaction = metrics.transactionMetrics.last
        let dns = milliseconds(transaction?.domainLookupStartDate, transaction?.domainLookupEndDate)
        let connect = milliseconds(transaction?.connectStartDate, transaction?.connectEndDate)
        let firstByte = milliseconds(transaction?.requestStartDate, transaction?.responseStartDate)
        let transfer = milliseconds(transaction?.responseStartDate, transaction?.responseEndDate)
        let imageContext: String
        if PixivNetworkConfiguration.isPixivImageHost(host) {
            let imageKey = PixivImageRequestLogContext.key(for: requestURL)
            let requestKind = PixivImageRequestLogContext.kind(for: requestURL)
            imageContext = " imageKey=\(imageKey) kind=\(requestKind)"
        } else {
            imageContext = ""
        }
        AppLog.network.debug(
            "URLSession metrics host=\(host, privacy: .public) status=\(statusCode) protocols=\(protocolDescription, privacy: .public) h3=\(didUseHTTP3) proxy=\(didUseProxy) durationMs=\(durationMs) responseBytes=\(responseBodyBytes) transactions=\(metrics.transactionMetrics.count)\(imageContext, privacy: .public) dnsMs=\(dns) connectMs=\(connect) ttfbMs=\(firstByte) transferMs=\(transfer) reused=\(transaction?.isReusedConnection ?? false)"
        )
    }
}
