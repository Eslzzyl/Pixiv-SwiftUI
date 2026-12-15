import Foundation
import os.log

/// 单个账号的认证凭证快照
struct AuthTokenSnapshot: Codable, Sendable, Equatable {
    var accessToken: String
    var refreshToken: String
    var phpSessId: String?
    var tokenExpiryISO8601: String?
}

/// 凭证加载结果
struct AuthCredentialLoadResult {
    let snapshot: AuthTokenSnapshot?
    let isProtectedDataUnavailable: Bool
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
        Logger.token.debug("服务端返回 expires_in=\(expiresIn)s (\(Double(expiresIn) / 60) 分钟)")
        Logger.token.debug("token 过期时间: \(expiryString, privacy: .public)")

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
            Logger.auth.error("Failed to save Web API session to keychain for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 加载账号凭证，并识别首次解锁前 Keychain 不可访问的锁定状态
    static func loadTokens(userId: String) -> AuthCredentialLoadResult {
        var keychainLocked = false

        func loadKeychainItem(_ type: KeychainHelper.AuthTokenType) -> String? {
            do {
                return try KeychainHelper.load(
                    service: KeychainHelper.Service.authTokens,
                    account: KeychainHelper.accountKey(userId: userId, type: type)
                )
            } catch let error as KeychainError where error.isInteractionNotAllowed {
                keychainLocked = true
                Logger.auth.debug("Keychain locked before first unlock for \(userId, privacy: .public) (\(type.rawValue, privacy: .public))")
                return nil
            } catch {
                Logger.auth.error("Failed to load keychain item \(type.rawValue, privacy: .public) for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }

        let keychainAccessToken = loadKeychainItem(.accessToken)
        let keychainRefreshToken = loadKeychainItem(.refreshToken)
        let keychainPHPSESSID = loadKeychainItem(.phpsessid)
        let keychainExpiry = loadKeychainItem(.tokenExpiry)

        if let keychainRefreshToken, !keychainRefreshToken.isEmpty {
            let snapshot = AuthTokenSnapshot(
                accessToken: keychainAccessToken ?? "",
                refreshToken: keychainRefreshToken,
                phpSessId: keychainPHPSESSID,
                tokenExpiryISO8601: keychainExpiry
            )

            if !UserDefaults.standard.bool(forKey: migrationKeyPrefix + userId) {
                if saveSnapshotToKeychain(snapshot, userId: userId) {
                    UserDefaults.standard.set(true, forKey: migrationKeyPrefix + userId)
                }
            }

            return AuthCredentialLoadResult(snapshot: snapshot, isProtectedDataUnavailable: false)
        }

        return AuthCredentialLoadResult(
            snapshot: nil,
            isProtectedDataUnavailable: keychainLocked
        )
    }

    /// 读取 token 过期时间
    static func loadTokenExpiry(userId: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let dateStr = try? KeychainHelper.load(
            service: KeychainHelper.Service.authTokens,
            account: KeychainHelper.accountKey(userId: userId, type: .tokenExpiry)
        ), let date = formatter.date(from: dateStr) {
            return date
        }
        return nil
    }

    /// 删除指定账号的 Keychain 凭证
    static func deleteTokens(userId: String) {
        do {
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .accessToken))
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .refreshToken))
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .phpsessid))
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .tokenExpiry))
        } catch {
            Logger.auth.error("Failed to delete tokens from keychain for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }

        UserDefaults.standard.removeObject(forKey: migrationKeyPrefix + userId)
    }

    // MARK: - Private Helpers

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
            Logger.auth.error("Failed to save tokens to keychain for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
