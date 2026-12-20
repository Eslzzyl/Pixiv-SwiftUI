import Foundation
import SwiftUI
import Observation
import os.log

@MainActor
@Observable
final class UserDetailStore {
    var userDetail: UserDetailResponse?
    var illusts: [Illusts] = []
    var mangas: [Illusts] = []
    var bookmarks: [Illusts] = []
    var novels: [Novel] = []
    var isLoadingDetail = false
    var error: AppError?

    let illustPager = FeedPagination<String>()
    let mangaPager = FeedPagination<String>()
    let bookmarkPager = FeedPagination<String>()
    let novelPager = FeedPagination<String>()

    private let userId: String
    private let authSession: AuthSessionProtocol
    private let api = PixivAPI.shared
    private let cache: CacheStorageProtocol = CacheManager.shared
    private var requestGeneration: UInt = 0
    private var removedBookmarkIDs = Set<Int>()
    private let expiration: CacheExpiration = .minutes(5)

    init(userId: String, authSession: AuthSessionProtocol = AccountStore.shared) {
        self.userId = userId
        self.authSession = authSession
        NotificationCenter.default.addObserver(forName: .accountDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.invalidateForAccountChange() }
        }
    }

    func fetchAll(forceRefresh: Bool = false) async {
        requestGeneration &+= 1
        if forceRefresh { removedBookmarkIDs.removeAll() }
        let generation = requestGeneration
        let accountGeneration = authSession.accountGeneration
        let owner = authSession.currentUserId
        let key = CacheManager.userDetailDataKey(userId: userId, ownerId: owner)
        if !forceRefresh, let cached: CachedUserDetailData = cache.get(forKey: key) {
            guard isCurrentRequest(generation: generation, accountGeneration: accountGeneration, userId: owner) else { return }
            userDetail = cached.detail
            illusts = cached.illusts
            mangas = cached.mangas
            bookmarks = cached.bookmarks
            novels = cached.novels
            illustPager.succeed(illustPager.beginRefresh(), next: cached.nextIllustsUrl, added: illusts.count)
            mangaPager.succeed(mangaPager.beginRefresh(), next: cached.nextMangasUrl, added: mangas.count)
            bookmarkPager.succeed(bookmarkPager.beginRefresh(), next: cached.nextBookmarksUrl, added: bookmarks.count)
            novelPager.succeed(novelPager.beginRefresh(), next: cached.nextNovelsUrl, added: novels.count)
            return
        }
        async let detail: Void = fetchDetail()
        async let illustrations: Void = fetchIllusts(refresh: true)
        async let manga: Void = fetchMangas(refresh: true)
        async let bookmarked: Void = fetchBookmarks(refresh: true)
        async let novel: Void = fetchNovels(refresh: true)
        _ = await (detail, illustrations, manga, bookmarked, novel)
        guard isCurrentRequest(generation: generation, accountGeneration: accountGeneration, userId: owner),
              let detail = userDetail, error == nil,
              illustPager.error == nil, mangaPager.error == nil, bookmarkPager.error == nil, novelPager.error == nil,
              !Task.isCancelled else { return }
        let data = CachedUserDetailData(detail: detail, illusts: illusts, mangas: mangas, bookmarks: bookmarks, novels: novels,
            nextIllustsUrl: illustPager.next, nextMangasUrl: mangaPager.next, nextBookmarksUrl: bookmarkPager.next,
            nextNovelsUrl: novelPager.next, timestamp: Date())
        cache.set(data, forKey: key, expiration: expiration)
        cache.set(detail, forKey: CacheManager.userDetailKey(userId: userId, ownerId: owner), expiration: expiration)
    }

    private func fetchDetail() async {
        let generation = requestGeneration
        let accountGeneration = authSession.accountGeneration
        let owner = authSession.currentUserId
        isLoadingDetail = true
        error = nil
        do {
            let detail = try await api.userAPI.getUserDetail(userId: userId)
            try Task.checkCancellation()
            guard isCurrentRequest(generation: generation, accountGeneration: accountGeneration, userId: owner) else { return }
            userDetail = detail
        } catch {
            guard isCurrentRequest(generation: generation, accountGeneration: accountGeneration, userId: owner) else { return }
            self.error = AppError.unknown(error)
        }
        if isCurrentRequest(generation: generation, accountGeneration: accountGeneration, userId: owner) { isLoadingDetail = false }
    }

    private func loadPage<Item>(pager: FeedPagination<String>, refresh: Bool, manual: Bool,
                                fetch: (String?) async throws -> ([Item], String?),
                                commit: ([Item], Bool) -> Int) async {
        let cursor = refresh ? nil : pager.next
        guard let token = refresh ? pager.beginRefresh() : pager.beginAppend(manual: manual) else { return }
        let generation = requestGeneration
        let accountGeneration = authSession.accountGeneration
        let owner = authSession.currentUserId
        do {
            let (items, next) = try await fetch(cursor)
            try Task.checkCancellation()
            guard pager.isCurrent(token), isCurrentRequest(generation: generation, accountGeneration: accountGeneration, userId: owner) else { return }
            let added = commit(items, refresh)
            pager.succeed(token, next: next, added: added)
        } catch {
            guard pager.isCurrent(token), isCurrentRequest(generation: generation, accountGeneration: accountGeneration, userId: owner) else { return }
            pager.fail(token, error: error)
        }
    }

    private func fetchIllusts(refresh: Bool, manual: Bool = false) async {
        await loadPage(pager: illustPager, refresh: refresh, manual: manual, fetch: { cursor in
            if let cursor { return try await self.api.userAPI.loadMoreIllusts(urlString: cursor) }
            return try await self.api.userAPI.getUserIllusts(userId: self.userId, type: "illust")
        }, commit: { items, refresh in
            if refresh { self.illusts = items.uniqueFeedItems(); return self.illusts.count }
            var ids = Set(self.illusts.map(\.id)); let new = items.filter { ids.insert($0.id).inserted }
            self.illusts.append(contentsOf: new); return new.count
        })
    }
    private func fetchMangas(refresh: Bool, manual: Bool = false) async {
        await loadPage(pager: mangaPager, refresh: refresh, manual: manual, fetch: { cursor in
            if let cursor { return try await self.api.userAPI.loadMoreIllusts(urlString: cursor) }
            return try await self.api.userAPI.getUserIllusts(userId: self.userId, type: "manga")
        }, commit: { items, refresh in
            if refresh { self.mangas = items.uniqueFeedItems(); return self.mangas.count }
            var ids = Set(self.mangas.map(\.id)); let new = items.filter { ids.insert($0.id).inserted }
            self.mangas.append(contentsOf: new); return new.count
        })
    }
    private func fetchBookmarks(refresh: Bool, manual: Bool = false) async {
        await loadPage(pager: bookmarkPager, refresh: refresh, manual: manual, fetch: { cursor in
            if let cursor {
                let response: IllustsResponseDTO = try await self.api.fetchNext(urlString: cursor)
                return (response.illusts.map { $0.toDomain() }, response.nextUrl)
            }
            return try await self.api.userAPI.getUserBookmarksIllusts(userId: self.userId)
        }, commit: { items, refresh in
            let available = items.filter { !self.removedBookmarkIDs.contains($0.id) }
            if refresh { self.bookmarks = available.uniqueFeedItems(); return self.bookmarks.count }
            var ids = Set(self.bookmarks.map(\.id)); let new = available.filter { ids.insert($0.id).inserted }
            self.bookmarks.append(contentsOf: new); return new.count
        })
    }
    private func fetchNovels(refresh: Bool, manual: Bool = false) async {
        await loadPage(pager: novelPager, refresh: refresh, manual: manual, fetch: { cursor in
            if let cursor { return try await self.api.userAPI.loadMoreNovels(urlString: cursor) }
            return try await self.api.userAPI.getUserNovels(userId: self.userId)
        }, commit: { items, refresh in
            if refresh { self.novels = items.uniqueFeedItems(); return self.novels.count }
            var ids = Set(self.novels.map(\.id)); let new = items.filter { ids.insert($0.id).inserted }
            self.novels.append(contentsOf: new); return new.count
        })
    }

    func loadMoreIllusts(manual: Bool = false) async { await fetchIllusts(refresh: manual && (illustPager.next == nil || illustPager.failedRefresh), manual: manual) }
    func loadMoreMangas(manual: Bool = false) async { await fetchMangas(refresh: manual && (mangaPager.next == nil || mangaPager.failedRefresh), manual: manual) }
    func loadMoreBookmarks(manual: Bool = false) async { await fetchBookmarks(refresh: manual && (bookmarkPager.next == nil || bookmarkPager.failedRefresh), manual: manual) }
    func loadMoreNovels(manual: Bool = false) async { await fetchNovels(refresh: manual && (novelPager.next == nil || novelPager.failedRefresh), manual: manual) }
    func refresh() async { await fetchAll(forceRefresh: true) }

    func removeBookmark(illustId: Int) {
        removedBookmarkIDs.insert(illustId)
        bookmarks.removeAll { $0.id == illustId }
        let owner = authSession.currentUserId
        guard !owner.isEmpty else { return }
        cache.remove(forKey: CacheManager.userDetailDataKey(userId: userId, ownerId: owner))
        cache.remove(forKey: CacheManager.userDetailKey(userId: userId, ownerId: owner))
    }

    private func invalidateForAccountChange() {
        requestGeneration &+= 1
        illustPager.reset(); mangaPager.reset(); bookmarkPager.reset(); novelPager.reset()
        userDetail = nil; illusts = []; mangas = []; bookmarks = []; novels = []
        removedBookmarkIDs.removeAll()
        error = nil; isLoadingDetail = false
        Task { await fetchAll(forceRefresh: true) }
    }
    private func isCurrentRequest(generation: UInt, accountGeneration: UInt, userId: String) -> Bool {
        requestGeneration == generation && authSession.accountGeneration == accountGeneration && authSession.currentUserId == userId
    }
    func toggleFollow() async {
        guard let detail = userDetail else { return }
        let generation = requestGeneration
        let accountGeneration = authSession.accountGeneration
        let owner = authSession.currentUserId
        do {
            if detail.user.isFollowed { try await api.userAPI.unfollowUser(userId: userId) } else { try await api.userAPI.followUser(userId: userId) }
            let updated = try await api.userAPI.getUserDetail(userId: userId)
            guard isCurrentRequest(generation: generation, accountGeneration: accountGeneration, userId: owner) else { return }
            userDetail = updated
            cache.remove(forKey: CacheManager.userDetailDataKey(userId: userId, ownerId: owner))
            cache.set(updated, forKey: CacheManager.userDetailKey(userId: userId, ownerId: owner), expiration: expiration)
        } catch {
            guard isCurrentRequest(generation: generation, accountGeneration: accountGeneration, userId: owner) else { return }
            self.error = AppError.unknown(error)
        }
    }
}
