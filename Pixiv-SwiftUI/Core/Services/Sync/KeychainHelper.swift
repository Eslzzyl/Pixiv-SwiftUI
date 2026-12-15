import Foundation
import Security

enum KeychainHelper {
    static func save(_ value: String, service: String, account: String) throws {
        let data = Data(value.utf8)
        let query = baseQuery(service: service, account: account)

        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecParam {
            let legacyAttributes: [String: Any] = [
                kSecValueData as String: data,
            ]
            updateStatus = SecItemUpdate(query as CFDictionary, legacyAttributes as CFDictionary)
        }

        if updateStatus == errSecSuccess {
            return
        }

        guard updateStatus == errSecItemNotFound else {
            throw KeychainError.unhandledStatus(updateStatus)
        }

        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecParam {
            var legacyAddAttributes = query
            legacyAddAttributes[kSecValueData as String] = data
            status = SecItemAdd(legacyAddAttributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw KeychainError.unhandledStatus(status)
        }
    }

    static func load(service: String, account: String) throws -> String? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)

        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
                throw KeychainError.invalidData
            }
            return value
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.unhandledStatus(status)
        }
    }

    static func delete(service: String, account: String) throws {
        let query = baseQuery(service: service, account: account)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unhandledStatus(status)
        }
    }

    // MARK: - Constants

    enum Service {
        static let webDAV = (Bundle.main.bundleIdentifier ?? "Pixiv-SwiftUI") + ".webdav-sync"
        static let authTokens = (Bundle.main.bundleIdentifier ?? "com.pixiv.auth.tokens") + ".auth"
    }

    enum AuthTokenType: String {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case phpsessid = "phpsessid"
        case tokenExpiry = "token_expiry"
    }

    static func accountKey(userId: String, type: AuthTokenType) -> String {
        "\(userId).\(type.rawValue)"
    }

    private static func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

enum KeychainError: LocalizedError {
    case invalidData
    case unhandledStatus(OSStatus)

    var isInteractionNotAllowed: Bool {
        if case .unhandledStatus(errSecInteractionNotAllowed) = self {
            return true
        }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .invalidData:
            return "钥匙串中的凭据损坏，无法读取"
        case .unhandledStatus(let status):
            return "钥匙串访问失败（状态码：\(status)）"
        }
    }
}
