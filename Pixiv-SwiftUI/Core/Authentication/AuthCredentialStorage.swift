import Foundation
import os.log

/// 单个账号的认证凭证快照
struct AuthTokenSnapshot {
    var accessToken: String
    var refreshToken: String
    var phpSessId: String?
    var tokenExpiryISO8601: String?
}

/// 凭证加载结果
enum AuthCredentialLoadResult {
    /// 成功读到完整凭证
    case loaded(AuthTokenSnapshot)
    /// 钥匙串可正常读取，但没有可用的 refresh token（确实没有凭证）
    case noCredentials
    /// 至少有一个 App 登录凭证条目暂时读不到（例如设备尚未首次解锁）；不能当作未登录，也不能写回钥匙串
    case temporarilyUnavailable
}

/// 单条钥匙串数据的读取结果
private enum KeychainItemReadResult {
    case value(String)
    case notFound
    case unreadable(KeychainError)

    var stringValue: String? {
        if case .value(let value) = self {
            return value
        }
        return nil
    }
}

/// 认证凭证存储：仅使用 Keychain
enum AuthCredentialStorage {
    private static let migrationKeyPrefix = "auth_keychain_accessibility_migrated_v1_"

    /// 保存完整认证凭证到 Keychain
    @discardableResult
    static func saveTokens(
        userId: String,
        accessToken: String,
        refreshToken: String,
        phpSessId: String?,
        expiresIn: Int
    ) -> Bool {
        let expiryDate = Date().addingTimeInterval(TimeInterval(expiresIn))
        let expiryString = ISO8601DateFormatter().string(from: expiryDate)
        AppLog.token.debug("服务端返回 expires_in=\(expiresIn)s (\(Double(expiresIn) / 60) 分钟)")
        AppLog.token.debug("token 过期时间: \(expiryString, privacy: .public)")

        let snapshot = AuthTokenSnapshot(
            accessToken: accessToken,
            refreshToken: refreshToken,
            phpSessId: phpSessId,
            tokenExpiryISO8601: expiryString
        )

        let keychainSaved = saveSnapshotToKeychain(snapshot, userId: userId)
        if keychainSaved {
            UserDefaults.standard.set(true, forKey: migrationKeyPrefix + userId)
        }
        return keychainSaved
    }

    /// 单独更新 Web API PHPSESSID
    static func savePHPSESSID(userId: String, phpSessId: String?) {
        do {
            if let phpSessId {
                try KeychainHelper.save(
                    phpSessId,
                    service: KeychainHelper.Service.authTokens,
                    account: KeychainHelper.accountKey(userId: userId, type: .phpsessid)
                )
            } else {
                try KeychainHelper.delete(
                    service: KeychainHelper.Service.authTokens,
                    account: KeychainHelper.accountKey(userId: userId, type: .phpsessid)
                )
            }
        } catch {
            AppLog.auth.error("Failed to save Web API session to keychain for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 加载账号凭证：区分「确实没有凭证」与「暂时读不到凭证」。
    /// App 登录所需的字段（accessToken / refreshToken / expiry）只要有一条读取失败就返回
    /// `.temporarilyUnavailable`，不写回钥匙串，避免用空值覆盖已有凭证；
    /// Web 会话的 PHPSESSID 读取失败不影响已读到的 App 凭证，照常返回 `.loaded`，
    /// 但本次不会写回钥匙串，避免把已有的 Web Cookie 覆盖为空。
    static func loadTokens(userId: String) -> AuthCredentialLoadResult {
        let accessToken = readKeychainItem(.accessToken, userId: userId)
        let refreshToken = readKeychainItem(.refreshToken, userId: userId)
        let phpSessId = readKeychainItem(.phpsessid, userId: userId)
        let expiry = readKeychainItem(.tokenExpiry, userId: userId)

        if case .unreadable = accessToken { return .temporarilyUnavailable }
        if case .unreadable = refreshToken { return .temporarilyUnavailable }
        if case .unreadable = expiry { return .temporarilyUnavailable }

        let isPHPSESSIDUnreadable: Bool
        if case .unreadable = phpSessId {
            isPHPSESSIDUnreadable = true
            AppLog.auth.debug("PHPSESSID temporarily unreadable for \(userId, privacy: .public), continuing with loaded App credentials")
        } else {
            isPHPSESSIDUnreadable = false
        }

        guard let refreshTokenValue = refreshToken.stringValue, !refreshTokenValue.isEmpty else {
            return .noCredentials
        }

        let snapshot = AuthTokenSnapshot(
            accessToken: accessToken.stringValue ?? "",
            refreshToken: refreshTokenValue,
            phpSessId: phpSessId.stringValue,
            tokenExpiryISO8601: expiry.stringValue
        )

        // 所有条目都已确认（存在或确实不存在）后才执行一次无障碍属性迁移；
        // PHPSESSID 没读到时先跳过，等下次完整读出后再写回，避免删掉已有的 Web Cookie。
        if !isPHPSESSIDUnreadable, !UserDefaults.standard.bool(forKey: migrationKeyPrefix + userId) {
            if saveSnapshotToKeychain(snapshot, userId: userId) {
                UserDefaults.standard.set(true, forKey: migrationKeyPrefix + userId)
            }
        }

        return .loaded(snapshot)
    }

    /// 删除指定账号的 Keychain 凭证
    static func deleteTokens(userId: String) {
        do {
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .accessToken))
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .refreshToken))
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .phpsessid))
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .tokenExpiry))
        } catch {
            AppLog.auth.error("Failed to delete tokens from keychain for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }

        UserDefaults.standard.removeObject(forKey: migrationKeyPrefix + userId)
    }

    // MARK: - Private Helpers

    private static func readKeychainItem(
        _ type: KeychainHelper.AuthTokenType,
        userId: String
    ) -> KeychainItemReadResult {
        do {
            if let value = try KeychainHelper.load(
                service: KeychainHelper.Service.authTokens,
                account: KeychainHelper.accountKey(userId: userId, type: type)
            ) {
                return .value(value)
            }
            return .notFound
        } catch let error as KeychainError {
            if error.isInteractionNotAllowed {
                AppLog.auth.debug("Keychain locked before first unlock for \(userId, privacy: .public) (\(type.rawValue, privacy: .public))")
            } else {
                AppLog.auth.error("Failed to load keychain item \(type.rawValue, privacy: .public) for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            return .unreadable(error)
        } catch {
            AppLog.auth.error("Failed to load keychain item \(type.rawValue, privacy: .public) for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .unreadable(.invalidData)
        }
    }

    @discardableResult
    private static func saveSnapshotToKeychain(_ snapshot: AuthTokenSnapshot, userId: String) -> Bool {
        do {
            try KeychainHelper.save(snapshot.accessToken, service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .accessToken))
            try KeychainHelper.save(snapshot.refreshToken, service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .refreshToken))
            if let phpSessId = snapshot.phpSessId {
                try KeychainHelper.save(phpSessId, service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .phpsessid))
            } else {
                try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .phpsessid))
            }
            if let expiry = snapshot.tokenExpiryISO8601 {
                try KeychainHelper.save(expiry, service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .tokenExpiry))
            }
            return true
        } catch {
            AppLog.auth.error("Failed to save tokens to keychain for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
