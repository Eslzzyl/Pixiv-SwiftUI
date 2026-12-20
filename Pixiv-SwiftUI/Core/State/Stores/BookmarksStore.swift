import Observation
import Foundation
import SwiftUI
import Combine
import os.log

@MainActor
@Observable
class BookmarksStore {
    private(set) var bookmarksRevision: UInt = 0
    var bookmarks: [Illusts] = [] {
        didSet { bookmarksRevision &+= 1 }
    }
    let pager = FeedPagination<String>()
    var isLoadingBookmarks: Bool { pager.isLoading }
    var error: AppError? { pager.error }
    var nextUrlBookmarks: String? { pager.next }
    var bookmarkRestrict: String = "public"

    private let api = PixivAPI.shared
    private let cache: CacheStorageProtocol
    private let authSession: AuthSessionProtocol
    private let settings: AppSettingsProtocol
    private let expiration: CacheExpiration = .minutes(5)

    init(authSession: AuthSessionProtocol = AccountStore.shared, settings: AppSettingsProtocol = UserSettingStore.shared, cache: CacheStorageProtocol = CacheManager.shared) {
        self.authSession = authSession
        self.settings = settings
        self.cache = cache
    }

    func cancelCurrentFetch() { pager.reset() }

    func removeBookmark(illustId: Int) {
        pager.cancel()
        bookmarks.removeAll { $0.id == illustId }
        let userId = authSession.currentUserId
        guard !userId.isEmpty else { return }
        for restrict in ["public", "private"] {
            cache.remove(forKey: CacheManager.bookmarksKey(userId: userId, restrict: restrict))
        }
    }

    func fetchBookmarks(userId: String, forceRefresh: Bool = false) async {
        let generation = authSession.accountGeneration
        let restrict = bookmarkRestrict
        guard isCurrentAccount(userId, generation), forceRefresh || !pager.isLoading else { return }
        let token = pager.beginRefresh()
        let key = CacheManager.bookmarksKey(userId: userId, restrict: restrict)
        if !forceRefresh, let cached: ([Illusts], String?) = cache.get(forKey: key) {
            var seen = Set<Int>()
            bookmarks = cached.0.filter { seen.insert($0.id).inserted }
            pager.succeed(token, next: cached.1, added: bookmarks.count)
            return
        }
        do {
            let (items, next) = try await api.userAPI.getUserBookmarksIllusts(userId: userId, restrict: restrict)
            guard pager.isCurrent(token), isCurrentAccount(userId, generation), bookmarkRestrict == restrict else { return }
            try Task.checkCancellation()
            var seen = Set<Int>()
            bookmarks = items.filter { seen.insert($0.id).inserted }
            pager.succeed(token, next: next, added: bookmarks.count)
            cache.set((bookmarks, next), forKey: key, expiration: expiration)
            await syncToBookmarkCache(illusts: bookmarks, userId: userId, restrict: restrict)
        } catch {
            guard pager.isCurrent(token), isCurrentAccount(userId, generation) else { return }
            pager.fail(token, error: error)
        }
    }

    func refreshBookmarks(userId: String? = nil) async {
        let target = userId.flatMap { $0.isEmpty ? nil : $0 } ?? authSession.currentUserId
        async let fetch: Void = fetchBookmarks(userId: target, forceRefresh: true)
        async let delay: Void = Task.sleep(for: .milliseconds(1000))
        _ = try? await (fetch, delay)
    }

    func loadMoreBookmarks(manual: Bool = false) async {
        guard let next = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        let generation = authSession.accountGeneration
        let userId = authSession.currentUserId
        let restrict = bookmarkRestrict
        do {
            let response: IllustsResponseDTO = try await api.fetchNext(urlString: next)
            guard pager.isCurrent(token), isCurrentAccount(userId, generation), bookmarkRestrict == restrict else { return }
            try Task.checkCancellation()
            var seen = Set(bookmarks.map(\.id))
            let added = response.illusts.map { $0.toDomain() }.filter { seen.insert($0.id).inserted }
            bookmarks.append(contentsOf: added)
            pager.succeed(token, next: response.nextUrl, added: added.count)
            await syncToBookmarkCache(illusts: added, userId: userId, restrict: restrict)
        } catch {
            guard pager.isCurrent(token), isCurrentAccount(userId, generation) else { return }
            pager.fail(token, error: error)
        }
    }

    private func isCurrentAccount(_ userId: String, _ generation: UInt) -> Bool {
        authSession.accountGeneration == generation && authSession.currentUserId == userId
    }

    private func syncToBookmarkCache(illusts: [Illusts], userId: String, restrict: String) async {
        guard settings.bookmarkCacheEnabled else { return }
        BookmarkCacheStore.shared.batchAddOrUpdateCache(illusts: illusts, ownerId: userId, bookmarkRestrict: restrict)
    }
}
