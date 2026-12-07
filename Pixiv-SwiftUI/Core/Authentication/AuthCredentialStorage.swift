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

/// 认证凭证存储：Keychain 为主，沙盒 Application Support 为侧载容错镜像备份
enum AuthCredentialStorage {
    private struct FallbackStore: Codable {
        var accounts: [String: AuthTokenSnapshot] = [:]
    }

    private static let migrationKeyPrefix = "auth_keychain_accessibility_migrated_v1_"

    /// 保存完整认证凭证到 Keychain 和沙盒备份，任一存储成功即返回 true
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
        let fallbackSaved = saveSnapshotToFallback(snapshot, userId: userId)

        return keychainSaved || fallbackSaved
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

        let loaded = loadFallbackStore()
        var store = loaded.store ?? FallbackStore()
        if var existing = store.accounts[userId] {
            existing.phpSessId = phpSessId
            store.accounts[userId] = existing
            _ = writeFallbackStore(store)
        } else if let phpSessId {
            store.accounts[userId] = AuthTokenSnapshot(
                accessToken: "",
                refreshToken: "",
                phpSessId: phpSessId,
                tokenExpiryISO8601: nil
            )
            _ = writeFallbackStore(store)
        }
    }

    /// 加载账号凭证，支持从沙盒备份自动恢复并识别首次解锁前锁定状态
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

        let fallbackLoaded = loadFallbackStore()
        let fallbackSnapshot = fallbackLoaded.store?.accounts[userId]

        if let keychainRefreshToken, !keychainRefreshToken.isEmpty {
            let snapshot = AuthTokenSnapshot(
                accessToken: keychainAccessToken ?? fallbackSnapshot?.accessToken ?? "",
                refreshToken: keychainRefreshToken,
                phpSessId: keychainPHPSESSID ?? fallbackSnapshot?.phpSessId,
                tokenExpiryISO8601: keychainExpiry ?? fallbackSnapshot?.tokenExpiryISO8601
            )

            if fallbackSnapshot != snapshot {
                _ = saveSnapshotToFallback(snapshot, userId: userId)
            }

            if !UserDefaults.standard.bool(forKey: migrationKeyPrefix + userId) {
                if saveSnapshotToKeychain(snapshot, userId: userId) {
                    UserDefaults.standard.set(true, forKey: migrationKeyPrefix + userId)
                }
            }

            return AuthCredentialLoadResult(snapshot: snapshot, isProtectedDataUnavailable: false)
        }

        if let fallbackSnapshot, !fallbackSnapshot.refreshToken.isEmpty {
            Logger.auth.info("从沙盒备份恢复账号凭证: \(userId, privacy: .public)")
            if !keychainLocked {
                if saveSnapshotToKeychain(fallbackSnapshot, userId: userId) {
                    UserDefaults.standard.set(true, forKey: migrationKeyPrefix + userId)
                }
            }
            return AuthCredentialLoadResult(snapshot: fallbackSnapshot, isProtectedDataUnavailable: false)
        }

        return AuthCredentialLoadResult(
            snapshot: nil,
            isProtectedDataUnavailable: keychainLocked || fallbackLoaded.isLocked
        )
    }

    /// 读取 token 过期时间（优先 Keychain，回退沙盒备份）
    static func loadTokenExpiry(userId: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let dateStr = try? KeychainHelper.load(
            service: KeychainHelper.Service.authTokens,
            account: KeychainHelper.accountKey(userId: userId, type: .tokenExpiry)
        ), let date = formatter.date(from: dateStr) {
            return date
        }

        if let dateStr = loadFallbackStore().store?.accounts[userId]?.tokenExpiryISO8601,
           let date = formatter.date(from: dateStr) {
            return date
        }

        return nil
    }

    /// 删除指定账号的 Keychain 与沙盒备份凭证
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

        let loaded = loadFallbackStore()
        if var store = loaded.store, store.accounts.removeValue(forKey: userId) != nil {
            _ = writeFallbackStore(store)
        }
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

    @discardableResult
    private static func saveSnapshotToFallback(_ snapshot: AuthTokenSnapshot, userId: String) -> Bool {
        let loaded = loadFallbackStore()
        guard !loaded.isLocked else {
            Logger.auth.error("Fallback credential file is locked; skipping overwrite for \(userId, privacy: .public)")
            return false
        }
        var store = loaded.store ?? FallbackStore()
        store.accounts[userId] = snapshot
        return writeFallbackStore(store)
    }

    private static func fallbackFileURL() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let bundleId = Bundle.main.bundleIdentifier ?? "org.eu.eslzzyl.Pixiv-SwiftUI"
        return appSupport
            .appendingPathComponent(bundleId, isDirectory: true)
            .appendingPathComponent("auth_credentials.json", isDirectory: false)
    }

    private static func loadFallbackStore() -> (store: FallbackStore?, isLocked: Bool) {
        guard let fileURL = fallbackFileURL() else {
            return (nil, false)
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return (nil, false)
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let store = try JSONDecoder().decode(FallbackStore.self, from: data)
            return (store, false)
        } catch {
            let nsError = error as NSError
            let isLocked = (nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.Code.fileReadNoPermission.rawValue)
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(POSIXError.Code.EPERM.rawValue))
            if isLocked {
                Logger.auth.debug("Fallback credential file unavailable before first unlock")
                return (nil, true)
            }
            Logger.auth.error("Failed to read fallback credential file: \(error.localizedDescription, privacy: .public)")
            return (nil, false)
        }
    }

    private static func writeFallbackStore(_ store: FallbackStore) -> Bool {
        guard var fileURL = fallbackFileURL() else {
            return false
        }

        do {
            let directoryURL = fileURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: directoryURL.path) {
                try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            }

            let data = try JSONEncoder().encode(store)
            #if os(iOS)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: fileURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            #endif

            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? fileURL.setResourceValues(resourceValues)
            return true
        } catch {
            Logger.auth.error("Failed to write fallback credential file: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
