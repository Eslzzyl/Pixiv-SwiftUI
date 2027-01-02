import Foundation
import os.log

/// 网络请求的基础配置
final class NetworkClient {
    static let shared = NetworkClient()

    private let transfers = PixivTransferCoordinator()
    let maxDownloadRetryCount = 3
    let minimumParallelDownloadSize: Int64 = 1024 * 1024
    let downloadRangeSize: Int64 = 1024 * 1024

    private init() {}

    var useDirectConnection: Bool { NetworkModeStore.shared.useDirectConnection }
    var networkGeneration: UInt64 { transfers.generation }

    func checkNetworkGeneration(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard generation == networkGeneration else { throw CancellationError() }
    }

    /// 发送 GET 请求
    func get<T: Decodable>(
        from url: URL,
        headers: [String: String] = [:],
        responseType: T.Type,
        isLongContent: Bool = false
    ) async throws -> T {
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = headers
        return try await perform(request, responseType: responseType, isLongContent: isLongContent)
    }

    /// 发送 POST 请求
    func post<T: Decodable>(
        to url: URL,
        body: Data? = nil,
        headers: [String: String] = [:],
        responseType: T.Type,
        isLongContent: Bool = false
    ) async throws -> T {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.allHTTPHeaderFields = headers
        return try await perform(request, responseType: responseType, isLongContent: isLongContent)
    }

    /// 下载文件
    func download(
        from url: URL,
        headers: [String: String] = [:],
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> (URL, URLResponse) {
        try await concurrentDownload(
            from: url,
            headers: headers,
            destinationURL: nil,
            concurrency: UserSettingStore.shared.userSetting.downloadConcurrency
        ) { received, total in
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
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil,
        deadline: PixivRequestDeadline? = nil
    ) async throws -> Data {
        try await fetchImageDataWithResponse(from: url, headers: headers, onProgress: onProgress, deadline: deadline).0
    }

    func fetchImageDataWithResponse(
        from url: URL,
        headers: [String: String] = [:],
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil,
        deadline: PixivRequestDeadline? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = headers
        return try await transfers.send(
            request,
            destination: .image(PixivImageRequestLogContext.key(for: url), onProgress),
            deadline: deadline ?? PixivRequestDeadline(timeoutInterval: 300)
        )
    }

    /// 执行请求
    private func perform<T: Decodable>(
        _ request: URLRequest,
        responseType: T.Type,
        isLongContent: Bool
    ) async throws -> T {
        let deadline = PixivRequestDeadline(timeoutInterval: request.timeoutInterval)
        let generation = networkGeneration
        return try await LogContext.withContext(["req": LogContext.makeID()]) {
            var request = request
            if hasAuthorizationHeader(request.allHTTPHeaderFields ?? [:]), AccountStore.shared.isTokenExpired() {
                try? await SessionManager.shared.refreshTokenIfNeeded()
                SessionManager.shared.applyFreshAuthHeaders(to: &request)
            }
            var refreshed = false
            while true {
                try checkNetworkGeneration(generation)
                debugPrintRequest(request)
                let (data, response) = try await transfers.send(request, deadline: deadline)
                if (200...299).contains(response.statusCode) {
                    let decoded = try decodeResponse(data: data, responseType: responseType)
                    debugPrintSuccess(request, data: data)
                    return decoded
                }
                debugPrintResponse(response, data: data, isLongContent: isLongContent)
                let headers = request.allHTTPHeaderFields ?? [:]
                guard !refreshed, shouldRefreshToken(statusCode: response.statusCode, headers: headers, data: data) else {
                    throw NetworkError.httpError(response.statusCode)
                }
                #if DEBUG
                AppLog.token.debug("检测到 OAuth 错误，尝试刷新 token...")
                #endif
                try await SessionManager.shared.refreshTokenIfNeeded(failedToken: bearerToken(from: headers), force: true)
                #if DEBUG
                AppLog.token.info("Token 刷新成功，重试请求")
                #endif
                refreshed = true
                SessionManager.shared.applyFreshAuthHeaders(to: &request)
            }
        }
    }

    func downloadFileWithByteProgress(
        from url: URL,
        headers: [String: String],
        destinationURL: URL? = nil,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil,
        maxRetryCount: Int? = nil,
        deadline: PixivRequestDeadline? = nil
    ) async throws -> (URL, URLResponse) {
        let file = destinationURL ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tmp")
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = headers
        do {
            let (_, response) = try await transfers.send(
                request,
                destination: .file(PixivFileTransfer(url: file, progress: onProgress)),
                deadline: deadline ?? PixivRequestDeadline(timeoutInterval: 300),
                maxRetries: maxRetryCount ?? 1
            )
            try Task.checkCancellation()
            return (file, response)
        } catch {
            if destinationURL == nil { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }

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

    nonisolated func parseContentRange(_ value: String?) -> (start: Int64, end: Int64, total: Int64)? {
        pixivContentRange(value)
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
            guard let responseString = String(data: data, encoding: .utf8), !responseString.isEmpty else { return }
            let trimmed = responseString.trimmingCharacters(in: .whitespacesAndNewlines)
            if response.mimeType == "text/html" || trimmed.hasPrefix("<") {
                AppLog.network.debug("错误详情: HTML 响应（\(responseString.count) 字符，已省略正文）")
                return
            }
            let redacted = responseString.redactingSensitiveValues()
            let limit = isLongContent ? 2000 : 1000
            let detail = redacted.count > limit ? String(redacted.prefix(limit)) + "…(已截断)" : redacted
            AppLog.network.debug("错误详情: \(detail)")
    }

    /// 获取原始响应文本（用于 HTML 响应）
    func getRaw(url: URL, headers: [String: String] = [:]) async throws -> String {
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = headers

        #if DEBUG
        AppLog.network.debug("GET \(url.absoluteString, privacy: .public)")
        #endif

        let (data, httpResponse) = try await transfers.send(request)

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
        let (_, httpResponse) = try await transfers.send(request)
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
