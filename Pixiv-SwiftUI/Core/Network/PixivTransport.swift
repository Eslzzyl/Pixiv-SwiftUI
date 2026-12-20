import Foundation

typealias PixivTransportResult = (Data, HTTPURLResponse)

@MainActor
protocol PixivTransport {
    func send(_ request: URLRequest, body: PixivTransferBody?, deadline: PixivRequestDeadline) async throws -> PixivTransportResult
}

struct PixivURLSessionTransport: PixivTransport {
    let session: URLSession
    private let delegate: PixivURLSessionDelegate
    private static let idleTimeout: TimeInterval = 30

    init(officialImages: Bool) {
        let delegate = PixivURLSessionDelegate()
        self.delegate = delegate
        session = officialImages ? Self.makeDirectImageSession(delegate: delegate) : Self.makeSession(delegate: delegate)
    }

    func send(_ request: URLRequest, body: PixivTransferBody?, deadline: PixivRequestDeadline) async throws -> PixivTransportResult {
        var request = request
        try deadline.apply(to: &request)
        request.timeoutInterval = min(request.timeoutInterval, Self.idleTimeout)
        if let body {
            let response = try await delegate.stream(session: session, request: request, body: body)
            return (try body.finish(), response)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NetworkError.invalidResponse }
        return (data, http)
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
        config.timeoutIntervalForRequest = idleTimeout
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
        config.timeoutIntervalForRequest = idleTimeout
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = false
        if #available(macOS 15.4, iOS 18.4, *) {
            config.usesClassicLoadingMode = true
        }
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }
}

struct PixivNativeDirectTransport: PixivTransport {
    let useTCP: Bool

    func send(_ request: URLRequest, body: PixivTransferBody?, deadline: PixivRequestDeadline) async throws -> PixivTransportResult {
        let connection = PixivDirectConnection.shared
        guard let body else {
            if useTCP { return try await connection.tcpData(for: request, deadline: deadline) }
            return try await connection.data(for: request, deadline: deadline)
        }
        let response: HTTPURLResponse
        if useTCP {
            (response, _) = try await connection.tcpStream(
                for: request, deadline: deadline, onResponse: body.receive, onBody: body.append
            )
        } else {
            (response, _) = try await connection.stream(
                for: request, deadline: deadline, onResponse: body.receive, onBody: body.append
            )
        }
        try Task.checkCancellation()
        return (try body.finish(), response)
    }
}
