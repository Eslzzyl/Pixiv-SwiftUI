import Foundation

struct PixivFileTransfer {
    let url: URL
    let progress: PixivTransferDestination.Progress?
    private let retryState = PixivDownloadRetryState()

    init(url: URL, progress: PixivTransferDestination.Progress?) {
        self.url = url
        self.progress = progress
    }

    func prepare(request: inout URLRequest) throws -> PixivTransferBody {
        let downloaded = try prepareDownloadResume(for: &request, destinationURL: url, retryState: retryState)
        let range = parseRequestRange(request.value(forHTTPHeaderField: "Range"))
        let validator = pixivStrongEntityTag(request.value(forHTTPHeaderField: "If-Range"))
        let writer = PixivDownloadFileWriter(destinationURL: url, onProgress: progress)
        return PixivTransferBody(writer: writer) { [retryState] response in
            guard pixivResponseUsesIdentityEncoding(response) else {
                throw PixivDirectConnectionError.unsupportedContentEncoding
            }
            let partial = response.statusCode == 206
            let total: Int64?
            if partial {
                guard let range,
                      let content = pixivContentRange(response.value(forHTTPHeaderField: "Content-Range")),
                      content.start == range.start,
                      content.end == min(range.end ?? content.total - 1, content.total - 1),
                      validator == nil || pixivStrongEntityTag(response.value(forHTTPHeaderField: "ETag")) == validator else {
                    throw NetworkError.rangeNotSupported
                }
                total = content.total
            } else {
                total = response.expectedContentLength > 0 ? response.expectedContentLength : nil
            }
            try writer.begin(append: partial && downloaded > 0, receivedBytes: partial ? downloaded : 0, totalBytes: total)
            retryState.update(from: response)
        }
    }

    func restartIfPartial() throws -> Bool {
        guard fileSize(at: url) > 0 else { return false }
        try truncateFile(at: url)
        retryState.reset()
        return true
    }

    private func prepareDownloadResume(
        for request: inout URLRequest,
        destinationURL: URL,
        retryState: PixivDownloadRetryState
    ) throws -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: destinationURL.path(percentEncoded: false)),
              let fileSize = attributes[.size] as? NSNumber else {
            return 0
        }

        let downloadedBytes = fileSize.int64Value
        guard downloadedBytes > 0 else { return downloadedBytes }

        let originalRange = request.value(forHTTPHeaderField: "Range")
        if let parsedRange = parseRequestRange(originalRange),
           let end = parsedRange.end,
           downloadedBytes >= end - parsedRange.start + 1 {
            try truncateFile(at: destinationURL)
            return 0
        }

        if let validator = retryState.strongValidator
            ?? pixivStrongEntityTag(request.value(forHTTPHeaderField: "If-Range")) {
            request.setValue(validator, forHTTPHeaderField: "If-Range")
            request.setValue(
                resumedRangeHeader(originalRange: originalRange, downloadedBytes: downloadedBytes),
                forHTTPHeaderField: "Range"
            )
            return downloadedBytes
        }

        try truncateFile(at: destinationURL)
        return 0
    }

    private func fileSize(at url: URL) -> Int64 {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value
    }

    private func truncateFile(at url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.close()
    }

    private func parseRequestRange(_ value: String?) -> (start: Int64, end: Int64?)? {
        guard let value else { return nil }
        let components = value.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "=", maxSplits: 1)
        guard components.count == 2,
              components[0].caseInsensitiveCompare("bytes") == .orderedSame else {
            return nil
        }
        let range = components[1].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard range.count == 2,
              let start = Int64(range[0]),
              start >= 0 else {
            return nil
        }
        let end: Int64?
        if range[1].isEmpty {
            end = nil
        } else if let parsedEnd = Int64(range[1]), parsedEnd >= start {
            end = parsedEnd
        } else {
            return nil
        }
        return (start, end)
    }

    private func resumedRangeHeader(originalRange: String?, downloadedBytes: Int64) -> String {
        guard let originalRange,
              let rangeValue = originalRange.split(separator: "=", maxSplits: 1).last else {
            return "bytes=\(downloadedBytes)-"
        }

        let rangeParts = rangeValue.split(separator: "-", maxSplits: 1).map(String.init)
        guard let originalStart = rangeParts.first.flatMap(Int64.init) else {
            return "bytes=\(downloadedBytes)-"
        }

        let resumedStart = originalStart + downloadedBytes
        if rangeParts.count > 1,
           let originalEnd = Int64(rangeParts[1]),
           resumedStart <= originalEnd {
            return "bytes=\(resumedStart)-\(originalEnd)"
        }

        return "bytes=\(resumedStart)-"
    }
}
