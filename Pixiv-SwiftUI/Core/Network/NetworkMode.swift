import Foundation
import SwiftUI
import Combine
import Observation

enum NetworkMode: String, Codable, CaseIterable, Identifiable {
    case normal
    case direct
    case ech
    case customProxy

    var id: String { rawValue }

    nonisolated var isDirect: Bool {
        switch self {
        case .direct, .ech:
            true
        case .normal, .customProxy:
            false
        }
    }

    var displayName: String {
        switch self {
        case .normal:
            return String(localized: "标准模式")
        case .direct:
            return String(localized: "HTTP/3 直连模式")
        case .ech:
            return String(localized: "ECH 直连模式（实验性）")
        case .customProxy:
            return String(localized: "自定义代理")
        }
    }

    var description: String {
        switch self {
        case .normal:
            return String(localized: "依赖系统 VPN 连接 Pixiv。")
        case .direct:
            return String(localized: "优先使用 HTTP/3 直连访问 Pixiv。")
        case .ech:
            return String(localized: "Pixiv API 使用 TCP 严格 ECH 直连，失败时不会回退；图片连接方式单独设置。")
        case .customProxy:
            return String(localized: "仅通过指定的 HTTP CONNECT 或 SOCKS5 代理访问 Pixiv。")
        }
    }

    var iconName: String {
        switch self {
        case .normal:
            return "network"
        case .direct:
            return "wifi"
        case .ech:
            return "lock.shield"
        case .customProxy:
            return "point.3.connected.trianglepath.dotted"
        }
    }
}

@Observable
final class NetworkModeStore {
    static let shared = NetworkModeStore()

    var currentMode: NetworkMode {
        didSet {
            guard currentMode != .customProxy || hasUsableCustomProxyConfiguration else {
                currentMode = oldValue
                return
            }
            UserDefaults.standard.set(currentMode.rawValue, forKey: networkModeKey)
            CacheManager.shared.clearAll()
            PixivProxySessionConfiguration.reconfigureKingfisherDownloader(
                proxy: activeCustomProxy
            )
            NotificationCenter.default.post(name: .networkModeDidChange, object: nil)
            NotificationCenter.default.post(name: .refreshCurrentPage, object: nil)
        }
    }

    var selectedImageDomain: PixivImageDomain {
        didSet {
            guard selectedImageDomain != oldValue else { return }
            UserDefaults.standard.set(selectedImageDomain.rawValue, forKey: PixivImageDomain.userDefaultsKey)
            NotificationCenter.default.post(name: .imageDomainDidChange, object: nil)
            NotificationCenter.default.post(name: .refreshCurrentPage, object: nil)
        }
    }

    private(set) var customProxyConfiguration: CustomProxyConfiguration?

    private let networkModeKey = "networkMode"
    private let customProxyConfigurationKey = "customProxyConfiguration"
    private var customProxyPassword = ""

    init() {
        let savedConfiguration = Self.loadCustomProxyConfiguration()
        let savedPassword = (try? CustomProxyCredentialStore.loadPassword()) ?? ""
        let customProxyIsAvailable = savedConfiguration.map { configuration in
            configuration.username.isEmpty || !savedPassword.isEmpty
        } ?? false
        customProxyConfiguration = savedConfiguration
        customProxyPassword = savedPassword
        let savedImageDomain = UserDefaults.standard.string(forKey: PixivImageDomain.userDefaultsKey)
        selectedImageDomain = savedImageDomain.flatMap(PixivImageDomain.init(rawValue:)) ?? .pixivOrigin

        if let rawValue = UserDefaults.standard.string(forKey: networkModeKey),
           let mode = NetworkMode(rawValue: rawValue) {
            currentMode = mode == .customProxy && !customProxyIsAvailable ? .normal : mode
        } else {
            currentMode = .direct
        }
        UserDefaults.standard.set(currentMode.rawValue, forKey: networkModeKey)

        PixivProxySessionConfiguration.reconfigureKingfisherDownloader(
            proxy: activeCustomProxy
        )
    }

    func setMode(_ mode: NetworkMode) {
        currentMode = mode
    }

    func saveCustomProxyConfiguration(
        _ configuration: CustomProxyConfiguration,
        password: String
    ) throws {
        let validatedConfiguration = try configuration.validated()
        guard validatedConfiguration.username.isEmpty == password.isEmpty else {
            throw CustomProxyConfigurationError.incompleteCredentials
        }

        try CustomProxyCredentialStore.savePassword(password)
        let data = try JSONEncoder().encode(validatedConfiguration)
        UserDefaults.standard.set(data, forKey: customProxyConfigurationKey)
        customProxyConfiguration = validatedConfiguration
        customProxyPassword = password
        currentMode = .customProxy
    }

    func toggleMode() {
        currentMode = currentMode == .normal ? .direct : .normal
    }

    var useDirectConnection: Bool {
        currentMode.isDirect
    }

    var activeCustomProxy: ActiveCustomProxy? {
        guard currentMode == .customProxy,
              hasUsableCustomProxyConfiguration,
              let customProxyConfiguration else {
            return nil
        }
        return ActiveCustomProxy(configuration: customProxyConfiguration, password: customProxyPassword)
    }

    var hasUsableCustomProxyConfiguration: Bool {
        guard let customProxyConfiguration else { return false }
        return customProxyConfiguration.username.isEmpty || !customProxyPassword.isEmpty
    }

    func loadCustomProxyPassword() -> String {
        customProxyPassword
    }

    private static func loadCustomProxyConfiguration() -> CustomProxyConfiguration? {
        guard let data = UserDefaults.standard.data(forKey: "customProxyConfiguration"),
              let configuration = try? JSONDecoder().decode(CustomProxyConfiguration.self, from: data),
              let validatedConfiguration = try? configuration.validated() else {
            return nil
        }
        return validatedConfiguration
    }
}

struct NetworkModeKey: EnvironmentKey {
    static let defaultValue: NetworkModeStore = .shared
}

extension EnvironmentValues {
    var networkModeStore: NetworkModeStore {
        get { self[NetworkModeKey.self] }
        set { self[NetworkModeKey.self] = newValue }
    }
}
