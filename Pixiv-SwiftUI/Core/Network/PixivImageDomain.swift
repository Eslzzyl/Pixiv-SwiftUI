import Foundation

enum PixivImageDomain: String, CaseIterable, Identifiable, Sendable {
    case pixivOrigin = "pixiv-origin"
    case http3Relay = "http3-relay"
    case http3Origin = "http3-origin"

    nonisolated static let userDefaultsKey = "pixivImageDomain"

    nonisolated static var selected: PixivImageDomain {
        let rawValue = UserDefaults.standard.string(forKey: userDefaultsKey)
        return rawValue.flatMap(PixivImageDomain.init(rawValue:)) ?? .pixivOrigin
    }

    var id: String { rawValue }

    nonisolated var host: String {
        switch self {
        case .pixivOrigin, .http3Origin:
            "i.pximg.net"
        case .http3Relay:
            "i.pixiv.re"
        }
    }

    var displayName: String {
        switch self {
        case .pixivOrigin:
            String(localized: "Pixiv 官方（URLSession）")
        case .http3Relay:
            String(localized: "i.pixiv.re（HTTP/3 中转）")
        case .http3Origin:
            String(localized: "Pixiv 官方（HTTP/3，实验性）")
        }
    }

    var description: String {
        switch self {
        case .pixivOrigin:
            String(localized: "沿用 Pixiv 官方图片连接路径。")
        case .http3Relay:
            String(localized: "直连模式通过 i.pixiv.re 使用 HTTP/3；图片请求经第三方中转。")
        case .http3Origin:
            String(localized: "仅在直连模式下对 i.pximg.net 和 s.pximg.net 使用 HTTP/3；其他图片域名沿用原有连接方式。")
        }
    }
}
