import Foundation

nonisolated struct PixivHTTPFailure: Error {
    let response: HTTPURLResponse
}

nonisolated enum PixivTransferDestination: Sendable {
    typealias Progress = @Sendable (Int64, Int64?) -> Void

    case api
    case image(String, Progress?)
    case file(PixivFileTransfer)
}

nonisolated final class PixivTransferBody: @unchecked Sendable {
    private let imageKey: String?
    private let progress: PixivTransferDestination.Progress?
    private let writer: PixivDownloadFileWriter?
    private let prepare: (@Sendable (HTTPURLResponse) throws -> Void)?
    private var data = Data()
    private var total: Int64?
    private var expected: Int64?
    private var received: Int64 = 0
    private var reported: Int64 = 0
    private var progressInterval: Int64 = 64 * 1024

    init(imageKey: String, progress: PixivTransferDestination.Progress?) {
        self.imageKey = imageKey
        self.progress = progress
        writer = nil
        prepare = nil
    }

    init(writer: PixivDownloadFileWriter, prepare: @escaping @Sendable (HTTPURLResponse) throws -> Void) {
        self.writer = writer
        self.prepare = prepare
        imageKey = nil
        progress = nil
    }

    func receive(_ response: HTTPURLResponse) throws {
        guard (200...299).contains(response.statusCode) else {
            throw PixivHTTPFailure(response: response)
        }
        let range = pixivContentRange(response.value(forHTTPHeaderField: "Content-Range"))
        if response.statusCode == 206, let range {
            expected = range.end - range.start + 1
        } else if response.expectedContentLength >= 0, pixivResponseUsesIdentityEncoding(response) {
            expected = response.expectedContentLength
        }
        if let prepare {
            try prepare(response)
        } else if let imageKey {
            total = range?.total ?? expected
            if let total, total > 0 {
                progressInterval = max(1, min(progressInterval, total / 20))
            }
            if let expected, expected > 0 {
                data.reserveCapacity(Int(min(expected, 16 * 1024 * 1024)))
            }
            AppLog.network.debug(
                "image byte stream started imageKey=\(imageKey, privacy: .public) status=\(response.statusCode) expectedBytes=\(response.expectedContentLength) rangeTotal=\(range.map { String($0.total) } ?? "unknown") totalBytes=\(total.map(String.init) ?? "unknown") progressIntervalBytes=\(progressInterval)"
            )
            progress?(0, total)
        }
    }

    func append(_ chunk: Data) throws {
        received += Int64(chunk.count)
        if let expected, received > expected {
            throw PixivDirectConnectionError.incompleteResponse
        }
        if let writer {
            try writer.append(chunk)
        } else {
            data.append(chunk)
            if let progress, received - reported >= progressInterval {
                reported = received
                progress(received, total)
            }
        }
    }

    func finish() throws -> Data {
        try writer?.close()
        if let expected, received != expected {
            throw PixivDirectConnectionError.incompleteResponse
        }
        if let imageKey {
            if received != reported { progress?(received, total) }
            AppLog.network.debug(
                "image byte stream completed imageKey=\(imageKey, privacy: .public) receivedBytes=\(received) totalBytes=\(total.map(String.init) ?? "unknown")"
            )
        }
        return data
    }

    func close() throws {
        try writer?.close()
    }
}
