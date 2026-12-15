// swiftlint:disable file_length
import Foundation
import Network
import os.log

/// 网络请求的基础配置
final class NetworkClient {
    static let shared = NetworkClient()

    private let sessionDelegate: PixivURLSessionDelegate
    private var session: URLSession
    private var directImageSession: URLSession
    private let maxAutomaticRetryCount = 1
    private let directTCPFallbackPolicy = PixivDirectTCPFallbackPolicy()
    private let h3AttemptTimeout: TimeInterval = 10
    private let tcpFallbackTimeout: TimeInterval = 8
    let maxDownloadRetryCount = 3
    let minimumParallelDownloadSize: Int64 = 1024 * 1024
    let downloadRangeSize: Int64 = 1024 * 1024

    private init() {
        let sessionDelegate = PixivURLSessionDelegate()
        self.sessionDelegate = sessionDelegate
        self.session = Self.makeSession(delegate: sessionDelegate)
        self.directImageSession = Self.makeDirectImageSession(delegate: sessionDelegate)

        NotificationCenter.default.addObserver(
            forName: .networkModeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.recreateSession()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .imageDomainDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.directTCPFallbackPolicy.reset()
            }
        }
    }

    private static func makeSession(delegate: PixivURLSessionDelegate) -> URLSession {
        let networkMode = NetworkModeStore.shared.currentMode

        let config = URLSessionConfiguration.default
        let langCode = Locale.current.language.languageCode?.identifier ?? "en"
        let acceptLanguage = (langCode == "zh" || langCode.hasPrefix("zh-")) ? "zh-CN" : "en-US"
        config.httpAdditionalHeaders = [
            "User-Agent": "PixivIOSApp/6.7.1 (iOS 14.6; iPhone10,3) AppleWebKit/605.1.15",
            "Accept-Language": acceptLanguage,
            "Accept-Encoding": "gzip, deflate",
        ]
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = true

        if #available(macOS 15.4, iOS 18.4, *) {
            config.usesClassicLoadingMode = false
        }

        if networkMode == .direct {
            config.waitsForConnectivity = false
        } else {
            PixivProxySessionConfiguration.apply(NetworkModeStore.shared.activeCustomProxy, to: config)
        }

        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    private static func makeDirectImageSession(delegate: PixivURLSessionDelegate) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = [
            "User-Agent": "PixivIOSApp/6.7.1 (iOS 14.6; iPhone10,3) AppleWebKit/605.1.15",
            "Accept-Language": "zh-CN",
            "Accept-Encoding": "gzip, deflate",
        ]
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = false
        if #available(macOS 15.4, iOS 18.4, *) {
            config.usesClassicLoadingMode = true
        }
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    private func recreateSession() {
        let previousSession = session
        let previousDirectImageSession = directImageSession
        session = Self.makeSession(delegate: sessionDelegate)
        directImageSession = Self.makeDirectImageSession(delegate: sessionDelegate)
        cancelInFlightRequests(in: previousSession)
        cancelInFlightRequests(in: previousDirectImageSession)
        let fallbackPolicy = directTCPFallbackPolicy
        Task {
            await fallbackPolicy.reset()
            await PixivDirectConnection.shared.closeAllConnections()
        }
    }

    /// 是否启用 HTTP/3 优先网络路径
    var useDirectConnection: Bool {
        NetworkModeStore.shared.useDirectConnection
    }

    /// 取消所有进行中的 URLSession 请求（网络模式切换时调用）
    private func cancelInFlightRequests(in session: URLSession) {
        Task {
            let (dataTasks, uploadTasks, downloadTasks) = await session.tasks
            let allTasks = dataTasks + uploadTasks + downloadTasks
            allTasks.forEach { $0.cancel() }
            session.invalidateAndCancel()
            AppLog.network.debug("网络模式切换: 已取消 \(allTasks.count) 个进行中的请求")
        }
    }

    private func applyDirectRequestOptions(to request: inout URLRequest) {
        guard useDirectConnection,
              let host = request.url?.host,
              PixivNetworkConfiguration.supportsHTTP3DirectConnection(host: host) else {
            return
        }

        request.assumesHTTP3Capable = true
    }

    private func shouldUseDirectTransport(for request: URLRequest) -> Bool {
        guard useDirectConnection,
              let url = request.url,
              url.scheme?.lowercased() == "https",
              let host = url.host else {
            return false
        }

        return PixivNetworkConfiguration.supportsHTTP3DirectConnection(host: host)
    }

    private func shouldUseDirectImageSession(for request: URLRequest) -> Bool {
        guard useDirectConnection,
              let host = request.url?.host else {
            return false
        }

        return PixivNetworkConfiguration.isPixivImageHost(host)
    }

    private func makeDirectImageSessionRequest(_ request: URLRequest) -> URLRequest {
        guard let url = request.url,
              let originalHost = url.host,
              PixivNetworkConfiguration.isPixivImageHost(originalHost) else {
            return request
        }

        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.host = "s.pximg.net"

        var rewrittenRequest = request
        if let rewrittenURL = components?.url {
            rewrittenRequest.url = rewrittenURL
        }
        rewrittenRequest.setValue(originalHost, forHTTPHeaderField: "Host")
        rewrittenRequest.assumesHTTP3Capable = false
        return rewrittenRequest
    }

    /// 发送 GET 请求
    func get<T: Decodable>(
        from url: URL,
        headers: [String: String] = [:],
        responseType: T.Type,
        isLongContent: Bool = false
    ) async throws -> T {
        return try await urlSessionGet(from: url, headers: headers, responseType: responseType, isLongContent: isLongContent)
    }

    /// 发送 POST 请求
    func post<T: Decodable>(
        to url: URL,
        body: Data? = nil,
        headers: [String: String] = [:],
        responseType: T.Type,
        isLongContent: Bool = false
    ) async throws -> T {
        return try await urlSessionPost(to: url, body: body, headers: headers, responseType: responseType, isLongContent: isLongContent)
    }

    /// 下载文件
    func download(
        from url: URL,
        headers: [String: String] = [:],
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> (URL, URLResponse) {
        try await downloadWithByteProgress(from: url, headers: headers) { received, total in
            guard let onProgress else { return }

            if let total, total > 0 {
                onProgress(Double(received) / Double(total))
            } else {
                let mb = Double(received) / (1024.0 * 1024.0)
                let pseudoProgress = (1.0 - exp(-mb / 2.0)) * 0.9
                onProgress(pseudoProgress)
            }
        }
    }
    /// 获取图片数据。该路径直接在内存中返回响应内容，不创建临时文件。
    func fetchImageData(
        from url: URL,
        headers: [String: String] = [:],
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> Data {
        let (data, _) = try await fetchImageDataWithResponse(
            from: url,
            headers: headers,
            onProgress: onProgress
        )
        return data
    }

    func fetchImageDataWithResponse(
        from url: URL,
        headers: [String: String] = [:],
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        if let onProgress {
            return try await fetchImageDataWithByteProgress(
                from: url,
                headers: headers,
                onProgress: onProgress
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await urlSessionData(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw NetworkError.httpError(httpResponse.statusCode)
        }
        return (data, httpResponse)
    }

    private func fetchImageDataWithByteProgress(
        from url: URL,
        headers: [String: String],
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> (Data, HTTPURLResponse) {
        let imageKey = PixivImageRequestLogContext.key(for: url)
        var request = URLRequest(url: PixivNetworkConfiguration.routedImageURL(from: url))
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        applyDirectRequestOptions(to: &request)

        let requestSession: URLSession
        if shouldUseDirectImageSession(for: request) {
            request = makeDirectImageSessionRequest(request)
            requestSession = directImageSession
        } else {
            requestSession = session
        }

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await requestSession.bytes(for: request)
        } catch {
            guard !Task.isCancelled else { throw error }
            AppLog.network.error(
                "image byte stream retry via file stream imageKey=\(imageKey, privacy: .public) reason=\(error.localizedDescription, privacy: .public)"
            )
            let fallbackURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).image")
            defer {
                try? FileManager.default.removeItem(at: fallbackURL)
            }
            let (downloadURL, fallbackResponse) = try await downloadWithByteProgress(
                from: url,
                headers: headers,
                destinationURL: fallbackURL,
                concurrencyOverride: 1,
                onProgress: onProgress
            )
            guard let httpResponse = fallbackResponse as? HTTPURLResponse else {
                throw NetworkError.invalidResponse
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                throw NetworkError.httpError(httpResponse.statusCode)
            }
            let data = try Data(contentsOf: downloadURL)
            AppLog.network.info(
                "image byte stream file retry completed imageKey=\(imageKey, privacy: .public) receivedBytes=\(data.count) totalBytes=\(httpResponse.expectedContentLength)"
            )
            return (data, httpResponse)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw NetworkError.httpError(httpResponse.statusCode)
        }

        let rangeTotal = httpResponse.value(forHTTPHeaderField: "Content-Range")
            .flatMap { $0.split(separator: "/").last }
            .flatMap { Int64($0) }
        let total = rangeTotal ?? (httpResponse.expectedContentLength > 0 ? httpResponse.expectedContentLength : nil)
        let progressIntervalBytes = total.map {
            Int(max(1, min(Int64(64 * 1024), $0 / 20)))
        } ?? (64 * 1024)
        AppLog.network.debug(
            "image byte stream started imageKey=\(imageKey, privacy: .public) status=\(httpResponse.statusCode) expectedBytes=\(httpResponse.expectedContentLength) rangeTotal=\(rangeTotal.map(String.init) ?? "unknown") totalBytes=\(total.map(String.init) ?? "unknown") progressIntervalBytes=\(progressIntervalBytes)"
        )
        var data = Data()
        let expectedContentLength = httpResponse.expectedContentLength
        if expectedContentLength > 0, expectedContentLength < Int64(Int.max) {
            data.reserveCapacity(Int(expectedContentLength))
        }
        var buffer = Data()
        buffer.reserveCapacity(progressIntervalBytes)
        var received: Int64 = 0
        onProgress(0, total)

        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= progressIntervalBytes {
                try Task.checkCancellation()
                data.append(buffer)
                received += Int64(buffer.count)
                onProgress(received, total)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty {
            data.append(buffer)
            received += Int64(buffer.count)
            onProgress(received, total)
        }
        AppLog.network.debug(
            "image byte stream completed imageKey=\(imageKey, privacy: .public) receivedBytes=\(received) totalBytes=\(total.map(String.init) ?? "unknown")"
        )
        return (data, httpResponse)
    }

    /// 下载文件（字节级进度）
    func downloadWithByteProgress(
        from url: URL,
        headers: [String: String] = [:],
        destinationURL: URL? = nil,
        concurrencyOverride: Int? = nil,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> (URL, URLResponse) {
        let concurrency: Int
        if let concurrencyOverride {
            concurrency = concurrencyOverride
        } else {
            concurrency = await MainActor.run {
                UserSettingStore.shared.userSetting.downloadConcurrency
            }
        }
        return try await concurrentDownload(
            from: url,
            headers: headers,
            destinationURL: destinationURL,
            concurrency: concurrency,
            onProgress: onProgress
        )
    }

    // MARK: - URLSession 实现

    private func urlSessionGet<T: Decodable>(
        from url: URL,
        headers: [String: String],
        responseType: T.Type,
        isLongContent: Bool
    ) async throws -> T {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        return try await perform(request, responseType: responseType, isLongContent: isLongContent)
    }

    private func urlSessionPost<T: Decodable>(
        to url: URL,
        body: Data?,
        headers: [String: String],
        responseType: T.Type,
        isLongContent: Bool
    ) async throws -> T {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if let body = body {
            request.httpBody = body
        }

        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        return try await perform(request, responseType: responseType, isLongContent: isLongContent)
    }

    /// 执行请求
    private func perform<T: Decodable>(
        _ request: URLRequest,
        responseType: T.Type,
        isLongContent: Bool,
        retryCount: Int = 0
    ) async throws -> T {
        if retryCount == 0 {
            return try await LogContext.withContext(["req": LogContext.makeID()]) {
                try await performRequest(
                    request,
                    responseType: responseType,
                    isLongContent: isLongContent,
                    retryCount: 0
                )
            }
        }
        return try await performRequest(
            request,
            responseType: responseType,
            isLongContent: isLongContent,
            retryCount: retryCount
        )
    }

    private func performRequest<T: Decodable>(
        _ request: URLRequest,
        responseType: T.Type,
        isLongContent: Bool,
        retryCount: Int
    ) async throws -> T {
        var request = request
        let initialHeaders = request.allHTTPHeaderFields ?? [:]
        if retryCount == 0,
           hasAuthorizationHeader(initialHeaders),
           AccountStore.shared.isTokenExpired() {
            try? await SessionManager.shared.refreshTokenIfNeeded()
            SessionManager.shared.applyFreshAuthHeaders(to: &request)
        }

        applyDirectRequestOptions(to: &request)
        debugPrintRequest(request)

        let (data, response) = try await urlSessionData(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }

        if (200...299).contains(httpResponse.statusCode) {
            let decoded = try decodeResponse(data: data, responseType: responseType)
            debugPrintSuccess(request, data: data)
            return decoded
        }

        debugPrintResponse(httpResponse, data: data, isLongContent: isLongContent)

        if shouldRefreshToken(
            statusCode: httpResponse.statusCode,
            headers: request.allHTTPHeaderFields ?? [:],
            data: data
        ) {
            #if DEBUG
            AppLog.token.debug("检测到 OAuth 错误，尝试刷新 token...")
            #endif
            let failedToken = bearerToken(from: request.allHTTPHeaderFields ?? [:])
            try await SessionManager.shared.refreshTokenIfNeeded(failedToken: failedToken, force: true)

            #if DEBUG
            AppLog.token.info("Token 刷新成功，重试请求")
            #endif

            if retryCount < 1 {
                var newRequest = request
                SessionManager.shared.applyFreshAuthHeaders(to: &newRequest)
                return try await performRequest(newRequest, responseType: responseType, isLongContent: isLongContent, retryCount: retryCount + 1)
            }
        }

        throw NetworkError.httpError(httpResponse.statusCode)
    }

    func urlSessionDownloadWithByteProgress(
        from url: URL,
        headers: [String: String],
        destinationURL: URL? = nil,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil,
        maxRetryCount: Int? = nil
    ) async throws -> (URL, URLResponse) {
        let retryLimit = maxRetryCount ?? maxAutomaticRetryCount
        let tempURL = destinationURL ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tmp")
        if !FileManager.default.fileExists(atPath: tempURL.path(percentEncoded: false)) {
            FileManager.default.createFile(atPath: tempURL.path(percentEncoded: false), contents: nil)
        }

        var shouldCleanupTemporaryFile = destinationURL == nil
        defer {
            if shouldCleanupTemporaryFile {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        var retryCount = 0
        let retryState = PixivDownloadRetryState()
        var restartedFromBeginning = false
        while true {
            do {
                let result = try await urlSessionDownloadAttempt(
                    from: url,
                    headers: headers,
                    destinationURL: tempURL,
                    onProgress: onProgress,
                    retryState: retryState
                )
                shouldCleanupTemporaryFile = false
                return result
            } catch let error as URLSessionHTTPError {
                if error.statusCode == 416,
                   !pixivContainsHeader("Range", in: headers),
                   !restartedFromBeginning,
                   fileSize(at: tempURL) > 0 {
                    try truncateFile(at: tempURL)
                    retryState.reset()
                    restartedFromBeginning = true
                    continue
                }
                guard retryCount < retryLimit, isRetryableHTTPStatus(error.statusCode) else {
                    throw NetworkError.httpError(error.statusCode)
                }

                let delay = downloadRetryDelay(retryCount: retryCount, retryAfterMilliseconds: error.retryAfterMilliseconds)
                retryCount += 1
                try await waitBeforeRetry(milliseconds: delay)
            } catch NetworkError.rangeNotSupported {
                guard !pixivContainsHeader("Range", in: headers),
                      !restartedFromBeginning,
                      fileSize(at: tempURL) > 0 else {
                    throw NetworkError.rangeNotSupported
                }
                try truncateFile(at: tempURL)
                retryState.reset()
                restartedFromBeginning = true
            } catch {
                guard retryCount < retryLimit,
                      isRetryableNetworkError(error) else {
                    throw error
                }

                let delay = downloadRetryDelay(retryCount: retryCount)
                retryCount += 1
                try await waitBeforeRetry(milliseconds: delay)
            }
        }
    }

    private func urlSessionDownloadAttempt(
        from url: URL,
        headers: [String: String],
        destinationURL: URL,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?,
        retryState: PixivDownloadRetryState
    ) async throws -> (URL, URLResponse) {
        var request = URLRequest(url: PixivNetworkConfiguration.routedImageURL(from: url))
        applyDirectRequestOptions(to: &request)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let requestedRange = request.value(forHTTPHeaderField: "Range")
        let requestedIfRange = request.value(forHTTPHeaderField: "If-Range")

        var downloadedBytes = try prepareDownloadResume(
            for: &request,
            destinationURL: destinationURL,
            retryState: retryState
        )

        let usesDirectImageSession = shouldUseDirectImageSession(for: request)
        if shouldUseDirectTransport(for: request), !usesDirectImageSession {
            if await shouldPreferDirectTCP(for: request) {
                let tcpDeadline = PixivRequestDeadline(
                    timeoutInterval: min(request.timeoutInterval, tcpFallbackTimeout)
                )
                return try await directDownloadAttempt(
                    request: request,
                    destinationURL: destinationURL,
                    downloadedBytes: downloadedBytes,
                    onProgress: onProgress,
                    retryState: retryState,
                    deadline: tcpDeadline,
                    useTCPFallback: true,
                )
            }

            do {
                let h3Deadline = PixivNetworkConfiguration.isHTTP3ImageRelayHost(request.url?.host ?? "")
                    ? PixivRequestDeadline(timeoutInterval: min(request.timeoutInterval, h3AttemptTimeout))
                    : nil
                return try await directDownloadAttempt(
                    request: request,
                    destinationURL: destinationURL,
                    downloadedBytes: downloadedBytes,
                    onProgress: onProgress,
                    retryState: retryState,
                    deadline: h3Deadline
                )
            } catch {
                guard let host = request.url?.host,
                      PixivNetworkConfiguration.isHTTP3ImageRelayHost(host),
                      !(error is CancellationError),
                      isRetryableNetworkError(error) else {
                    throw error
                }

                if let origin = directOrigin(for: request) {
                    await directTCPFallbackPolicy.recordH3Failure(for: origin)
                }

                let partialBytes = fileSize(at: destinationURL)
                let validator = retryState.strongValidator
                var fallbackRequest = request
                let fallbackDownloadedBytes: Int64
                if partialBytes > 0, let validator {
                    fallbackDownloadedBytes = partialBytes
                    fallbackRequest.setValue(
                        validator,
                        forHTTPHeaderField: "If-Range"
                    )
                    fallbackRequest.setValue(
                        resumedRangeHeader(originalRange: requestedRange, downloadedBytes: partialBytes),
                        forHTTPHeaderField: "Range"
                    )
                } else {
                    try truncateFile(at: destinationURL)
                    retryState.reset()
                    fallbackDownloadedBytes = 0
                    fallbackRequest.setValue(requestedRange, forHTTPHeaderField: "Range")
                    fallbackRequest.setValue(requestedIfRange, forHTTPHeaderField: "If-Range")
                }
                fallbackRequest.assumesHTTP3Capable = false
                let tcpDeadline = PixivRequestDeadline(
                    timeoutInterval: min(request.timeoutInterval, tcpFallbackTimeout)
                )
                return try await directDownloadAttempt(
                    request: fallbackRequest,
                    destinationURL: destinationURL,
                    downloadedBytes: fallbackDownloadedBytes,
                    onProgress: onProgress,
                    retryState: retryState,
                    deadline: tcpDeadline,
                    useTCPFallback: true
                )
            }
        }

        if usesDirectImageSession {
            request = makeDirectImageSessionRequest(request)
        }

        let fileHandle = try FileHandle(forWritingTo: destinationURL)
        defer {
            try? fileHandle.close()
        }
        let imageSession = usesDirectImageSession ? directImageSession : session
        let (bytes, response) = try await imageSession.bytes(for: request)
        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            throw URLSessionHTTPError(
                statusCode: httpResponse.statusCode,
                retryAfterMilliseconds: retryAfterMilliseconds(for: httpResponse)
            )
        }

        let httpResponse = response as? HTTPURLResponse
        if httpResponse?.statusCode == 206 {
            guard let expectedRange = parseRequestRange(request.value(forHTTPHeaderField: "Range")),
                  let contentRange = parseContentRange(httpResponse?.value(forHTTPHeaderField: "Content-Range")),
                  contentRange.start == expectedRange.start,
                  expectedRange.end.map({ contentRange.end == $0 }) ?? true else {
                throw NetworkError.rangeNotSupported
            }
            if let ifRange = request.value(forHTTPHeaderField: "If-Range"),
               strongEntityTag(httpResponse?.value(forHTTPHeaderField: "ETag")) != strongEntityTag(ifRange) {
                throw NetworkError.rangeNotSupported
            }
        }
        if let httpResponse {
            retryState.update(from: httpResponse)
        }
        let isPartial = httpResponse?.statusCode == 206

        if !isPartial {
            downloadedBytes = 0
            try fileHandle.truncate(atOffset: 0)
        } else {
            try fileHandle.seekToEnd()
        }

        let totalBytes: Int64? = if let httpResponse,
                                   httpResponse.statusCode == 206,
                                   let contentRange = parseContentRange(httpResponse.value(forHTTPHeaderField: "Content-Range")) {
            contentRange.total
        } else if response.expectedContentLength > 0 {
            response.expectedContentLength + downloadedBytes
        } else {
            nil
        }

        var receivedBytes: Int64 = downloadedBytes
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)

        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                try Task.checkCancellation()
                try fileHandle.write(contentsOf: buffer)
                receivedBytes += Int64(buffer.count)
                onProgress?(receivedBytes, totalBytes)
                buffer.removeAll(keepingCapacity: true)
            }
        }

        if !buffer.isEmpty {
            try Task.checkCancellation()
            try fileHandle.write(contentsOf: buffer)
            receivedBytes += Int64(buffer.count)
            onProgress?(receivedBytes, totalBytes)
        }

        return (destinationURL, response)
    }

    private func directDownloadAttempt(
        request originalRequest: URLRequest,
        destinationURL: URL,
        downloadedBytes: Int64,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?,
        retryState: PixivDownloadRetryState,
        deadline: PixivRequestDeadline?,
        useTCPFallback: Bool = false
    ) async throws -> (URL, URLResponse) {
        var request = originalRequest
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let expectedRange = parseRequestRange(request.value(forHTTPHeaderField: "Range"))
        let requestedIfRange = request.value(forHTTPHeaderField: "If-Range")
        let writer = PixivDownloadFileWriter(destinationURL: destinationURL, onProgress: onProgress)
        defer { try? writer.close() }

        let handleResponse: @Sendable (HTTPURLResponse) throws -> Void = { response in
            guard (200...299).contains(response.statusCode) else {
                throw PixivDirectConnectionError.httpStatus(
                    response.statusCode,
                    retryAfterMilliseconds: pixivRetryAfterMilliseconds(response)
                )
            }
            guard pixivResponseUsesIdentityEncoding(response) else {
                throw PixivDirectConnectionError.unsupportedContentEncoding
            }

            let responseRange = pixivContentRange(response.value(forHTTPHeaderField: "Content-Range"))
            if response.statusCode == 206 {
                guard let expectedRange,
                      let responseRange,
                      responseRange.start == expectedRange.start,
                      expectedRange.end.map({ responseRange.end == $0 }) ?? true else {
                    throw PixivDirectConnectionError.invalidRangeResponse
                }
                if let requestedIfRange,
                   let expectedValidator = pixivStrongEntityTag(requestedIfRange),
                   pixivStrongEntityTag(response.value(forHTTPHeaderField: "ETag")) != expectedValidator {
                    throw PixivDirectConnectionError.invalidRangeResponse
                }
            }

            let append = response.statusCode == 206 && downloadedBytes > 0
            let totalBytes: Int64?
            if let responseRange {
                totalBytes = responseRange.total
            } else if response.expectedContentLength > 0 {
                totalBytes = response.expectedContentLength + (append ? downloadedBytes : 0)
            } else {
                totalBytes = nil
            }
            try writer.begin(
                append: append,
                receivedBytes: append ? downloadedBytes : 0,
                totalBytes: totalBytes
            )
            retryState.update(from: response)
        }

        let streamResult: (HTTPURLResponse, Int64)
        do {
            if useTCPFallback {
                streamResult = try await PixivDirectConnection.shared.tcpStream(
                    for: request,
                    deadline: deadline,
                    onResponse: handleResponse,
                    onBody: writer.append
                )
            } else {
                streamResult = try await PixivDirectConnection.shared.stream(
                    for: request,
                    deadline: deadline,
                    onResponse: handleResponse,
                    onBody: writer.append
                )
            }
        } catch {
            if useTCPFallback, let origin = directOrigin(for: request) {
                await directTCPFallbackPolicy.recordTCPFailure(for: origin)
            }
            if let directError = error as? PixivDirectConnectionError {
                if case let .httpStatus(statusCode, retryAfterMilliseconds) = directError {
                    throw URLSessionHTTPError(
                        statusCode: statusCode,
                        retryAfterMilliseconds: retryAfterMilliseconds
                    )
                }
                if case .invalidRangeResponse = directError {
                    throw NetworkError.rangeNotSupported
                }
            }
            throw error
        }

        try writer.close()
        if streamResult.0.statusCode == 206,
           let contentRange = parseContentRange(streamResult.0.value(forHTTPHeaderField: "Content-Range")),
           streamResult.1 != contentRange.end - contentRange.start + 1 {
            throw PixivDirectConnectionError.incompleteResponse
        }
        if let origin = directOrigin(for: request) {
            if useTCPFallback {
                _ = await directTCPFallbackPolicy.recordTCPSuccess(for: origin)
            } else {
                await directTCPFallbackPolicy.recordH3Success(for: origin)
            }
        }
        return (destinationURL, streamResult.0)

    }

    // MARK: - 工具方法

    private func hasAuthorizationHeader(_ headers: [String: String]) -> Bool {
        headers.contains { key, value in
            key.caseInsensitiveCompare("Authorization") == .orderedSame && !value.isEmpty
        }
    }

    private func bearerToken(from headers: [String: String]) -> String? {
        guard let header = headers.first(where: { key, _ in
            key.caseInsensitiveCompare("Authorization") == .orderedSame
        })?.value else {
            return nil
        }
        let prefix = "Bearer "
        if header.hasPrefix(prefix) {
            return String(header.dropFirst(prefix.count))
        }
        return header
    }

    private func isRefreshTokenRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod?.uppercased() == "POST",
              let url = request.url,
              url.host?.lowercased() == "oauth.secure.pixiv.net",
              url.path == "/auth/token",
              let body = request.httpBody,
              let bodyString = String(data: body, encoding: .utf8) else {
            return false
        }
        return bodyString.contains("grant_type=refresh_token")
    }

    /// 判断是否应将请求视为令牌失效。只对携带 Authorization 的业务请求刷新，
    /// 避免登录/刷新接口本身失败时误刷新旧账号。
    private func shouldRefreshToken(statusCode: Int, headers: [String: String], data: Data) -> Bool {
        guard hasAuthorizationHeader(headers) else { return false }

        if statusCode == 401 {
            return true
        }

        guard statusCode == 400,
              let errorResponse = try? decodeErrorMessage(data: data) else {
            return false
        }

        let error = errorResponse.error
        let details = [error.message ?? "", error.userMessage ?? "", error.reason ?? ""]
            .map { $0.lowercased() }
            .joined(separator: " ")
        return details.contains("oauth")
            || details.contains("token")
            || details.contains("authorization")
    }

    private func urlSessionData(
        for request: URLRequest,
        retryCount: Int = 0,
        deadline: PixivRequestDeadline? = nil
    ) async throws -> (Data, URLResponse) {
        let deadline = deadline ?? PixivRequestDeadline(timeoutInterval: request.timeoutInterval)
        var request = request
        try deadline.apply(to: &request)
        if let url = request.url {
            request.url = PixivNetworkConfiguration.routedImageURL(from: url)
        }
        applyDirectRequestOptions(to: &request)
        let retryRequest = request
        let usesDirectTransport = shouldUseDirectTransport(for: request)
        let result: (Data, URLResponse)
        var didAttemptTCPFallback = false
        do {
            if shouldUseDirectImageSession(for: request) {
                request = makeDirectImageSessionRequest(request)
                result = try await directImageSession.data(for: request)
            } else if usesDirectTransport {
                let method = request.httpMethod?.uppercased() ?? "GET"
                let canRetrySafely = method == "GET" || method == "HEAD" || isRefreshTokenRequest(request)
                let origin = directOrigin(for: request)

                if canRetrySafely, let origin, await directTCPFallbackPolicy.prefersTCP(for: origin) {
                    didAttemptTCPFallback = true
                    result = try await directTCPFallback(
                        for: request,
                        origin: origin,
                        deadline: deadline,
                        cause: "origin TCP preference"
                    )
                } else {
                    let h3Deadline = canRetrySafely
                        ? PixivRequestDeadline(timeoutInterval: min(deadline.remainingTimeInterval, h3AttemptTimeout))
                        : deadline
                    do {
                        result = try await PixivDirectConnection.shared.data(for: request, deadline: h3Deadline)
                    } catch {
                        guard canRetrySafely,
                              let origin,
                              isRetryableNetworkError(error),
                              deadline.remainingTimeInterval > 0 else {
                            throw error
                        }

                        await directTCPFallbackPolicy.recordH3Failure(for: origin)
                        didAttemptTCPFallback = true
                        result = try await directTCPFallback(
                            for: request,
                            origin: origin,
                            deadline: deadline,
                            cause: error.localizedDescription
                        )
                    }
                }
            } else {
                result = try await session.data(for: request)
            }
            try deadline.check()
            if usesDirectTransport,
               !didAttemptTCPFallback,
               let origin = directOrigin(for: request) {
                await directTCPFallbackPolicy.recordH3Success(for: origin)
            }
        } catch {
            guard !didAttemptTCPFallback,
                  retryCount < maxAutomaticRetryCount,
                  isRetryableURLSessionRequest(retryRequest),
                  isRetryableNetworkError(error) else {
                throw error
            }

            try await waitBeforeRetry(deadline: deadline)
            return try await urlSessionData(
                for: retryRequest,
                retryCount: retryCount + 1,
                deadline: deadline
            )
        }

        guard retryCount < maxAutomaticRetryCount,
              isRetryableURLSessionRequest(retryRequest),
              let httpResponse = result.1 as? HTTPURLResponse,
              isRetryableHTTPStatus(httpResponse.statusCode) else {
            return result
        }

        try await waitBeforeRetry(after: httpResponse, deadline: deadline)
        return try await urlSessionData(
            for: retryRequest,
            retryCount: retryCount + 1,
            deadline: deadline
        )
    }

    private func directOrigin(for request: URLRequest) -> String? {
        guard let url = request.url,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else {
            return nil
        }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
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
            ?? strongEntityTag(request.value(forHTTPHeaderField: "If-Range")) {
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

    private func shouldPreferDirectTCP(for request: URLRequest) async -> Bool {
        guard let host = request.url?.host,
              PixivNetworkConfiguration.isHTTP3ImageRelayHost(host),
              let origin = directOrigin(for: request) else {
            return false
        }
        return await directTCPFallbackPolicy.prefersTCP(for: origin)
    }

    private func directTCPFallback(
        for request: URLRequest,
        origin: String,
        deadline: PixivRequestDeadline,
        cause: String
    ) async throws -> (Data, URLResponse) {
        guard useDirectConnection else {
            throw CancellationError()
        }
        let timeout = min(deadline.remainingTimeInterval, tcpFallbackTimeout)
        guard timeout > 0 else {
            throw PixivDirectConnectionError.timedOut
        }

        let fallbackDeadline = PixivRequestDeadline(timeoutInterval: timeout)
        var fallbackRequest = request
        fallbackRequest.assumesHTTP3Capable = false
        try fallbackDeadline.apply(to: &fallbackRequest)

        AppLog.network.info(
            "HTTP/1.1 TCP fallback started origin=\(origin, privacy: .public) cause=\(cause, privacy: .public) timeout=\(timeout)"
        )

        let result: (Data, URLResponse)
        do {
            result = try await PixivDirectConnection.shared.tcpData(
                for: fallbackRequest,
                deadline: fallbackDeadline
            )
            try deadline.check()
            try fallbackDeadline.check()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            await directTCPFallbackPolicy.recordTCPFailure(for: origin)
            let errorDescription: String
            if let directError = error as? PixivDirectConnectionError,
               case .timedOut = directError {
                errorDescription = "HTTP/1.1 TCP 直连请求超时"
            } else {
                errorDescription = error.localizedDescription
            }
            AppLog.network.error(
                "HTTP/1.1 TCP fallback failed origin=\(origin, privacy: .public) cause=\(cause, privacy: .public) error=\(errorDescription, privacy: .public)"
            )
            throw PixivDirectConnectionError.directTCPFallbackFailed
        }

        let tcpPreferenceEnabled = await directTCPFallbackPolicy.recordTCPSuccess(for: origin)
        AppLog.network.info(
            "HTTP/1.1 TCP fallback completed origin=\(origin, privacy: .public) status=\((result.1 as? HTTPURLResponse)?.statusCode ?? -1) preferenceEnabled=\(tcpPreferenceEnabled) cooldown=30s"
        )
        return result
    }

    private func isRetryableURLSessionRequest(_ request: URLRequest) -> Bool {
        let method = request.httpMethod?.uppercased() ?? "GET"
        return method == "GET" || method == "HEAD" || isRefreshTokenRequest(request)
    }

    private func isRetryableNetworkError(_ error: Error) -> Bool {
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

    nonisolated func parseContentRange(_ value: String?) -> (start: Int64, end: Int64, total: Int64)? {
        pixivContentRange(value)
    }

    private func strongEntityTag(_ value: String?) -> String? {
        pixivStrongEntityTag(value)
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

    private func downloadRetryDelay(retryCount: Int, retryAfterMilliseconds: Int? = nil) -> Int {
        if let retryAfterMilliseconds {
            return min(max(retryAfterMilliseconds, 0), 10_000)
        }

        let exponent = min(max(retryCount, 0), 5)
        let baseDelay = min(500 * (1 << exponent), 10_000)
        return Int(Double(baseDelay) * Double.random(in: 0.75...1.25))
    }

    private func retryAfterMilliseconds(for response: HTTPURLResponse?) -> Int? {
        guard let retryAfter = response?.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !retryAfter.isEmpty else {
            return nil
        }

        if let seconds = Double(retryAfter), seconds.isFinite {
            return Int(min(max(seconds, 0), 10) * 1_000)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'"
        guard let retryDate = formatter.date(from: retryAfter) else { return nil }
        return Int(min(max(retryDate.timeIntervalSinceNow, 0), 10) * 1_000)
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

    private func retryDelayMilliseconds(for response: HTTPURLResponse?) -> Int {
        guard let retryAfter = response?.value(forHTTPHeaderField: "Retry-After"),
              let seconds = Double(retryAfter.trimmingCharacters(in: .whitespacesAndNewlines)),
              seconds.isFinite else {
            return 500
        }

        return Int(min(max(seconds, 0), 10) * 1000)
    }

    private func waitBeforeRetry(
        after response: HTTPURLResponse? = nil,
        milliseconds: Int? = nil,
        deadline: PixivRequestDeadline? = nil
    ) async throws {
        let delay = milliseconds ?? retryDelayMilliseconds(for: response)
        if let deadline {
            let remainingMilliseconds = deadline.remainingTimeInterval * 1_000
            guard remainingMilliseconds > Double(delay) else {
                throw PixivDirectConnectionError.timedOut
            }
        }
        AppLog.network.debug("请求将在 \(delay)ms 后自动重试")
        try await Task.sleep(for: .milliseconds(delay))
        try deadline?.check()
    }

    /// 解码错误响应
    private func decodeErrorMessage(data: Data) throws -> ErrorMessageResponse? {
        let decoder = JSONDecoder()
        return try? decoder.decode(ErrorMessageResponse.self, from: data)
    }

    /// 解码正常响应
    private func decodeResponse<T: Decodable>(data: Data, responseType: T.Type) throws -> T {
        // 如果请求者期望原始 Data，直接返回
        if T.self == Data.self, let rawData = data as? T {
            return rawData
        }
        // 如果期望 String，尝试转换
        if T.self == String.self, let string = String(data: data, encoding: .utf8) as? T {
            return string
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(responseType, from: data)
    }

    /// 调试：打印请求信息
    private func debugPrintRequest(_ request: URLRequest) {
            let url: String
            if var components = request.url.flatMap({
                URLComponents(url: $0, resolvingAgainstBaseURL: false)
            }) {
                components.user = nil
                components.password = nil
                if let queryItems = components.queryItems {
                    components.queryItems = queryItems.map {
                        URLQueryItem(name: $0.name, value: "<redacted>")
                    }
                }
                components.fragment = nil
                url = components.url?.absoluteString ?? "unknown"
            } else {
                url = "unknown"
            }
            let method = request.httpMethod ?? "GET"
            let directModeEnabled = useDirectConnection
            AppLog.network.debug(
                "request directModeEnabled=\(directModeEnabled) method=\(method, privacy: .public) url=\(url, privacy: .public)"
            )
    }

    /// 调试：打印成功信息
    private func debugPrintSuccess(_ request: URLRequest, data: Data) {
            do {
                if let json = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
                    if let illusts = json["illusts"] as? [Any] {
                        AppLog.network.info("成功获取 \(illusts.count) 个插画")
                    } else if let userPreviews = json["user_previews"] as? [Any] {
                        AppLog.network.debug("成功获取 \(userPreviews.count) 个用户预览")
                    } else {
                        AppLog.network.info("请求成功")
                    }
                } else {
                    AppLog.network.info("请求成功")
                }
            } catch {
                AppLog.network.info("请求成功")
            }
    }

    /// 调试：打印响应信息（仅失败时）
    private func debugPrintResponse(_ response: HTTPURLResponse, data: Data, isLongContent: Bool = false) {
            AppLog.network.debug("请求失败，状态码: \(response.statusCode)")
            if let responseString = String(data: data, encoding: .utf8), !responseString.isEmpty {
                AppLog.network.debug("错误详情: \(responseString.redactingSensitiveValues())")
            }
    }

    /// 获取原始响应文本（用于 HTML 响应）
    func getRaw(url: URL, headers: [String: String] = [:]) async throws -> String {
        return try await urlSessionGetRaw(url: url, headers: headers)
    }

    /// URLSession 模式获取原始响应文本
    private func urlSessionGetRaw(url: URL, headers: [String: String]) async throws -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        #if DEBUG
        AppLog.network.debug("GET \(url.absoluteString, privacy: .public)")
        #endif

        let (data, response) = try await urlSessionData(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            #if DEBUG
            AppLog.network.debug("请求失败，状态码: \(httpResponse.statusCode)")
            #endif
            throw NetworkError.httpError(httpResponse.statusCode)
        }

        guard let text = String(data: data, encoding: .utf8) else {
            throw NetworkError.invalidResponse
        }

        return text
    }

    /// 测试 Pixiv 网络连通性并返回往返延迟（毫秒）
    func testPixivConnection() async throws -> Int {
        guard let url = URL(string: "https://www.pixiv.net/") else {
            throw NetworkError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 8
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        let start = Date()
        let (_, response) = try await urlSessionData(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }
        guard (200...399).contains(httpResponse.statusCode) else {
            throw NetworkError.httpError(httpResponse.statusCode)
        }
        let elapsed = Int(Date().timeIntervalSince(start) * 1000)
        return max(1, elapsed)
    }
}

/// 网络请求错误
enum NetworkError: LocalizedError {
    case invalidURL
    case invalidResponse
    case httpError(Int)
    case decodingError(Error)
    case connectionError(String)
    case rangeNotSupported

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "无效的 URL"
        case .invalidResponse:
            return "无效的服务器响应"
        case .httpError(let code):
            return "HTTP 错误: \(code)"
        case .decodingError(let error):
            return "数据解析错误: \(error.localizedDescription)"
        case .connectionError(let message):
            return "连接错误: \(message)"
        case .rangeNotSupported:
            return "服务器不支持分段下载"
        }
    }
}

private struct URLSessionHTTPError: Error {
    let statusCode: Int
    let retryAfterMilliseconds: Int?
}

/// API 端点定义
enum APIEndpoint {
    static let baseURL = "https://app-api.pixiv.net"
    static let webBaseURL = "https://www.pixiv.net"
    static let ajaxBaseURL = "https://www.pixiv.net/ajax"
    static let oauthURL = "https://oauth.secure.pixiv.net"

    // 认证相关
    static let login = "/auth/token"
    static let authToken = "/auth/token"
    static let refreshToken = "/auth/token"

    // 推荐相关
    static let recommendIllusts = "/v1/illust/recommended"
    static let recommendManga = "/v1/manga/recommended"
    static let recommendNovels = "/v1/novel/recommended"

    // 用户相关
    static let userDetail = "/v1/user/detail"
    static let userIllusts = "/v1/user/illusts"
    static let userNovels = "/v1/user/novels"
    static let userRecommended = "/v1/user/recommended"

    // 插画相关
    static let illustDetail = "/v1/illust/detail"
    static let illustComments = "/v1/illust/comments"

    // 关注相关
    static let followIllusts = "/v2/illust/follow"
    static let userBookmarksIllust = "/v1/user/bookmarks/illust"
    static let userFollowing = "/v1/user/following"
    static let illustBookmarkDetail = "/v1/illust/bookmark/detail"

    // 搜索相关
    static let searchIllust = "/v1/search/illust"
    static let autoWords = "/v1/search/autocomplete"

    // 收藏相关
    static let bookmarkAdd = "/v2/illust/bookmark/add"
    static let bookmarkDelete = "/v1/illust/bookmark/delete"
}

/// 错误响应模型（用于解析 400 错误）
struct ErrorMessageResponse: Decodable {
    let error: ErrorResponse

    struct ErrorResponse: Decodable {
        let message: String?
        let userMessage: String?
        let reason: String?

        enum CodingKeys: String, CodingKey {
            case message
            case userMessage = "user_message"
            case reason
        }
    }
}
