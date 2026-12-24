import Foundation

struct FavoriteTagRecord: Codable, Equatable, Sendable, Identifiable {
    let tagName: String
    let createdAt: Date

    var id: String { tagName }
}

struct FavoriteTagUpdate: Identifiable {
    var illust: Illusts
    var tagNames: [String]
    var isRead: Bool
    var isHistorical: Bool

    var id: Int { illust.id }
}

struct FavoriteTagCheckStatus: Equatable, Sendable {
    var lastCheckedAt: Date?
    var isChecking: Bool
    var hasMore: Bool
    var errorMessage: String?
    var isInitialized: Bool
}

struct FavoriteTagSearchPage {
    let illusts: [Illusts]
    let nextURL: String?
}

@MainActor
protocol FavoriteTagsAPI: AnyObject {
    func searchTag(_ tagName: String, startDate: Date?, endDate: Date?) async throws -> FavoriteTagSearchPage
    func fetchNext(_ url: String) async throws -> FavoriteTagSearchPage
}

@MainActor
final class PixivFavoriteTagsAPI: FavoriteTagsAPI {
    private let pixivAPI: PixivAPI

    init(pixivAPI: PixivAPI = .shared) {
        self.pixivAPI = pixivAPI
    }

    func searchTag(_ tagName: String, startDate: Date?, endDate: Date?) async throws -> FavoriteTagSearchPage {
        let response = try await pixivAPI.searchAPI.searchIllustsPage(
            word: tagName,
            searchTarget: "exact_match_for_tags",
            sort: "date_desc",
            startDate: startDate,
            endDate: endDate,
            limit: 30
        )
        return FavoriteTagSearchPage(illusts: response.illusts, nextURL: response.nextUrl)
    }

    func fetchNext(_ url: String) async throws -> FavoriteTagSearchPage {
        let response: IllustsResponseDTO = try await pixivAPI.fetchNext(urlString: url)
        return FavoriteTagSearchPage(
            illusts: response.illusts.map { $0.toDomain() },
            nextURL: response.nextUrl
        )
    }
}
