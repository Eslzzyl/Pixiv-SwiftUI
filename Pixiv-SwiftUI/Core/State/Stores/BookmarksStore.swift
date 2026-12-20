import Observation
import Foundation
import SwiftUI
import Combine
import os.log

@MainActor
@Observable
class BookmarksStore {
    var bookmarks: [Illusts] = []
    var isLoadingBookmarks = false
    var error: AppError?
    var bookmarkRestrict: String = "public"

    var nextUrlBookmarks: String?
    private var loadingNextUrl: String?

    private let api = PixivAPI.shared
    private let cache: CacheStorageProtocol
    private let authSession: AuthSessionProtocol
    private let settings: AppSettingsProtocol

    private let expiration: CacheExpiration = .minutes(5)
    private var fetchGeneration: UInt = 0

    init(
        authSession: AuthSessionProtocol = AccountStore.shared,
        settings: AppSettingsProtocol = UserSettingStore.shared,
        cache: CacheStorageProtocol = CacheManager.shared
    ) {
        self.authSession = authSession
        self.settings = settings
        self.cache = cache
    }

    func cancelCurrentFetch() {
        AppLog.bookmark.debug("取消当前请求")
        fetchGeneration &+= 1
        loadingNextUrl = nil
        isLoadingBookmarks = false
        error = nil
    }

    func removeBookmark(illustId: Int) {
        fetchGeneration &+= 1
        loadingNextUrl = nil
        isLoadingBookmarks = false
        bookmarks.removeAll { $0.id == illustId }

        let userId = authSession.currentUserId
        guard !userId.isEmpty else { return }
        for restrict in ["public", "private"] {
            cache.remove(forKey: CacheManager.bookmarksKey(userId: userId, restrict: restrict))
        }
    }

    func fetchBookmarks(userId: String, forceRefresh: Bool = false) async {
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = userId
        let capturedRestrict = self.bookmarkRestrict
        let cacheKey = CacheManager.bookmarksKey(userId: userId, restrict: capturedRestrict)

        AppLog.bookmark.debug("fetchBookmarks: restrict=\(capturedRestrict, privacy: .public), userId=\(userId, privacy: .public), forceRefresh=\(forceRefresh)")

        guard requestAccountGeneration == authSession.accountGeneration,
              requestUserId == authSession.currentUserId else { return }

        if !forceRefresh {
            if let cached: ([Illusts], String?) = cache.get(forKey: cacheKey) {
                AppLog.bookmark.debug("从缓存加载: key=\(cacheKey, privacy: .public), count=\(cached.0.count)")
                self.bookmarks = cached.0
                self.nextUrlBookmarks = cached.1
                return
            }
            guard !isLoadingBookmarks else {
                AppLog.bookmark.debug("跳过: 已在加载中")
                return
            }
        } else if isLoadingBookmarks {
            cancelCurrentFetch()
        }

        let requestGeneration = fetchGeneration
        isLoadingBookmarks = true
        error = nil
        defer {
            if requestGeneration == fetchGeneration && requestAccountGeneration == authSession.accountGeneration {
                isLoadingBookmarks = false
            }
        }

        do {
            AppLog.bookmark.debug("开始网络请求: restrict=\(capturedRestrict, privacy: .public)")
            let (illusts, nextUrl) = try await api.userAPI.getUserBookmarksIllusts(userId: userId, restrict: capturedRestrict)

            guard requestGeneration == self.fetchGeneration,
                  requestAccountGeneration == self.authSession.accountGeneration,
                  requestUserId == self.authSession.currentUserId,
                  capturedRestrict == self.bookmarkRestrict else {
                AppLog.bookmark.debug("丢弃结果: restrict已改变, captured=\(capturedRestrict, privacy: .public), current=\(self.bookmarkRestrict, privacy: .public)")
                return
            }

            AppLog.bookmark.info("请求完成: restrict=\(capturedRestrict, privacy: .public), count=\(illusts.count)")
            self.bookmarks = illusts
            self.nextUrlBookmarks = nextUrl
            cache.set((illusts, nextUrl), forKey: cacheKey, expiration: expiration)

            Task { [weak self] in
                await self?.syncToBookmarkCache(illusts: illusts, userId: userId, restrict: capturedRestrict)
            }
        } catch {
            guard requestGeneration == self.fetchGeneration,
                  requestAccountGeneration == self.authSession.accountGeneration,
                  requestUserId == self.authSession.currentUserId else { return }
            if error is CancellationError {
                return
            }
            self.error = AppError.unknown(error)
            AppLog.bookmark.error("Failed to fetch bookmarks: \(error.localizedDescription, privacy: .public)")
        }
    }

    func refreshBookmarks(userId: String? = nil) async {
        let targetUserId: String
        if let userId, !userId.isEmpty {
            targetUserId = userId
        } else {
            targetUserId = authSession.currentUserId
        }
        async let fetch: Void = fetchBookmarks(userId: targetUserId, forceRefresh: true)
        async let minDuration: Void = Task.sleep(for: .milliseconds(1000))
        _ = try? await (fetch, minDuration)
    }

    func loadMoreBookmarks() async {
        guard let nextUrl = nextUrlBookmarks, !isLoadingBookmarks else { return }
        if nextUrl == loadingNextUrl { return }

        let requestGeneration = fetchGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId
        let requestRestrict = bookmarkRestrict

        loadingNextUrl = nextUrl
        isLoadingBookmarks = true
        defer {
            if requestGeneration == fetchGeneration && requestAccountGeneration == authSession.accountGeneration {
                isLoadingBookmarks = false
            }
        }

        do {
            let response: IllustsResponseDTO = try await api.fetchNext(urlString: nextUrl)
            guard requestGeneration == self.fetchGeneration,
                  requestAccountGeneration == self.authSession.accountGeneration,
                  requestUserId == self.authSession.currentUserId,
                  requestRestrict == self.bookmarkRestrict else {
                loadingNextUrl = nil
                return
            }
            self.bookmarks.append(contentsOf: response.illusts.map { $0.toDomain() })
            self.nextUrlBookmarks = response.nextUrl
            loadingNextUrl = nil

            await syncToBookmarkCache(illusts: response.illusts.map { $0.toDomain() }, userId: authSession.currentUserId, restrict: bookmarkRestrict)
        } catch {
            guard requestGeneration == self.fetchGeneration,
                  requestAccountGeneration == self.authSession.accountGeneration,
                  requestUserId == self.authSession.currentUserId else { return }
            self.error = AppError.unknown(error)
            AppLog.bookmark.error("Failed to load more bookmarks: \(error.localizedDescription, privacy: .public)")
            loadingNextUrl = nil
        }
    }

    private func syncToBookmarkCache(illusts: [Illusts], userId: String, restrict: String) async {
        guard settings.bookmarkCacheEnabled else { return }

        await MainActor.run {
            BookmarkCacheStore.shared.batchAddOrUpdateCache(
                illusts: illusts,
                ownerId: userId,
                bookmarkRestrict: restrict
            )
        }
    }
}
