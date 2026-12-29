import Foundation
import CoreGraphics

/// Pixiv Web「发现」页的内容分级
enum DiscoveryMode: String, CaseIterable, Hashable {
    /// 全部
    case all
    /// 仅全年龄
    case safe
    /// 仅 R-18
    case r18
}

/// Pixiv Web「发现」页的一条插画推荐
///
/// 数据来自 `/ajax/discovery/artworks`，字段按需取自响应中的
/// `recommendedIllusts` 与 `thumbnails.illust`，仅覆盖发现页展示所需。
struct DiscoveryArtwork: Identifiable {
    let id: Int
    let title: String
    let userID: String
    let userName: String
    let imageURL: String
    let width: Int
    let height: Int
    let tags: [String]
    let xRestrict: Int
    let aiType: Int
    let isMasked: Bool
    let illustType: Int
    let pageCount: Int
    let bookmarkIsPrivate: Bool?

    var isBookmarked: Bool { bookmarkIsPrivate != nil }

    /// 宽高比（width / height），异常尺寸时退回 1，避免瀑布流布局除零
    var safeAspectRatio: CGFloat {
        guard width > 0, height > 0 else { return 1 }
        return CGFloat(width) / CGFloat(height)
    }
}

/// 发现页接口错误
enum DiscoveryAPIError: LocalizedError {
    /// Web 会话不可用：未设置 PHPSESSID，或服务端返回 401
    ///
    /// 由 UI 直接引导用户完成 Web 登录，不视为普通网络失败。
    case webLoginRequired
    /// 服务端返回 `error: true` 的业务性拒绝，携带响应中的 message
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .webLoginRequired:
            return String(localized: "需要 Web 登录")
        case .rejected(let message):
            return message
        }
    }
}
