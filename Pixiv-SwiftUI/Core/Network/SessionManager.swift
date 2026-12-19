import Foundation
import CryptoKit
import os.log

/// 管理 App API 认证会话和 HTTP Headers
///
/// 职责：
/// - 持有当前 accessToken 对应的 auth headers
/// - 构建 X-Client-Time / X-Client-Hash 等固定头
/// - 提供 setAccessToken / clearAccessToken 接口
/// - Token 刷新（含自动重试防重入）
@MainActor
final class SessionManager {
    static let shared = SessionManager()

    private init() {}

    private let hashSalt = "28c1fdd170a5204386cb1313c7077b34f83e4aaf4aa829ce78c231e05b0bae2c"

    // MARK: - Token & Headers

    private var storedAccessToken: String?

    /// 当前缓存的认证请求头。`nil` 表示未登录。
    /// 每次读取时重新生成 `X-Client-Time` 与 `X-Client-Hash`，避免后台挂起后时间戳过期。
    var authHeaders: [String: String]? {
        guard let token = storedAccessToken, !token.isEmpty else {
            return nil
        }
        return buildAuthHeaders(for: token)
    }

    /// 当前 accessToken
    var currentAccessToken: String? {
        storedAccessToken
    }

    /// 设置访问令牌并更新内存认证状态
    func setAccessToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        storedAccessToken = trimmed.isEmpty ? nil : trimmed
    }

    /// 清除认证信息（登出时调用）
    func clearAccessToken() {
        storedAccessToken = nil
    }

    /// 根据当前 accessToken 构建请求头的便捷方法（用于 fetchNext 等场景）
    func buildHeaders(for token: String) -> [String: String] {
        buildAuthHeaders(for: token)
    }

    /// 使用最新令牌与签名时间戳更新请求头
    func applyFreshAuthHeaders(to request: inout URLRequest) {
        guard let headers = authHeaders else { return }
        for key in ["Authorization", "X-Client-Time", "X-Client-Hash"] {
            if let value = headers[key] {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
    }

    // MARK: - Token 刷新

    private var refreshTasks: [UInt: Task<Void, Error>] = [:]

    /// 刷新 token（如果需要）。
    /// 支持单飞防重入：多个并发请求同时发现 token 过期时，只有第一个会触发刷新，其余等待结果。
    func refreshTokenIfNeeded(failedToken: String? = nil, force: Bool = false) async throws {
        if let failedToken,
           !failedToken.isEmpty,
           let current = currentAccessToken,
           !current.isEmpty,
           current != failedToken {
            return
        }

        if !force && failedToken == nil && !AccountStore.shared.isTokenExpired() {
            return
        }

        let generation = AccountStore.shared.accountGeneration
        if let existingTask = refreshTasks[generation] {
            try await existingTask.value
            return
        }

        guard let targetAccount = AccountStore.shared.currentAccount,
              !targetAccount.refreshToken.isEmpty else {
            AppLog.token.debug("无 refreshToken，无法刷新")
            notifyTokenRefreshFailed(message: "无登录凭证，请重新登录")
            throw AppError.authenticationError("无登录凭证，请重新登录")
        }

        let targetUserId = targetAccount.userId
        let refreshToken = targetAccount.refreshToken

        let task = Task<Void, Error> {
            let authAPI = AuthAPI()
            do {
                let (newAccessToken, newRefreshToken, user, expiresIn) = try await authAPI.refreshAccessToken(refreshToken)

                guard AccountStore.shared.isCurrentAccount(generation: generation, userId: targetUserId),
                      let currentAccount = AccountStore.shared.currentAccount else {
                    return
                }

                currentAccount.accessToken = newAccessToken
                currentAccount.refreshToken = newRefreshToken
                currentAccount.userImage = user.profileImageUrls?.px170x170 ?? user.profileImageUrls?.medium ?? currentAccount.userImage
                currentAccount.name = user.name
                currentAccount.account = user.account
                currentAccount.mailAddress = user.mailAddress ?? currentAccount.mailAddress
                currentAccount.isPremium = (user.isPremium ?? false) ? 1 : 0
                currentAccount.xRestrict = user.xRestrict ?? 0
                currentAccount.isMailAuthorized = (user.isMailAuthorized ?? false) ? 1 : 0
                try AccountStore.shared.updateAccount(currentAccount, expiresIn: expiresIn)

                self.setAccessToken(newAccessToken)
                PixivAPI.shared.setAccessToken(newAccessToken)
                AccountStore.shared.tokenRefreshErrorMessage = ""
                AccountStore.shared.showTokenRefreshFailedToast = false

                AppLog.token.info("Token 刷新成功，已更新本地存储")
            } catch {
                AppLog.token.error("Token 刷新失败: \(error.localizedDescription, privacy: .public)")
                if AccountStore.shared.isCurrentAccount(generation: generation, userId: targetUserId),
                   Self.isCredentialRejectionError(error) {
                    notifyTokenRefreshFailed(message: error.localizedDescription)
                }
                throw error
            }
        }

        refreshTasks[generation] = task
        defer { refreshTasks[generation] = nil }
        try await task.value
    }

    private func notifyTokenRefreshFailed(message: String) {
        AccountStore.shared.tokenRefreshErrorMessage = message
        AccountStore.shared.showTokenRefreshFailedToast = true
    }

    private static func isCredentialRejectionError(_ error: Error) -> Bool {
        if case NetworkError.httpError(let statusCode) = error {
            return statusCode == 400 || statusCode == 401
        }
        return false
    }

    // MARK: - Private

    private var baseHeaders: [String: String] {
        var headers = [String: String]()
        let time = getIsoDate()
        headers["X-Client-Time"] = time
        headers["X-Client-Hash"] = getHash(time + hashSalt)
        headers["App-OS"] = "ios"
        headers["App-OS-Version"] = "14.6"
        headers["App-Version"] = "7.13.3"
        let langCode = Locale.current.language.languageCode?.identifier ?? "en"
        let acceptLanguage = (langCode == "zh" || langCode.hasPrefix("zh-")) ? "zh-CN" : "en-US"
        headers["Accept-Language"] = acceptLanguage
        return headers
    }

    private func buildAuthHeaders(for token: String) -> [String: String] {
        var headers = baseHeaders
        headers["Authorization"] = "Bearer \(token)"
        headers["Accept"] = "application/json"
        headers["Content-Type"] = "application/json"
        return headers
    }

    private func getIsoDate() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    private func getHash(_ string: String) -> String {
        let data = Data(string.utf8)
        let hash = Insecure.MD5.hash(data: data)
        return hash.map { String(format: "%02hhx", $0) }.joined()
    }
}
