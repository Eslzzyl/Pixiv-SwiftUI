import Observation
import Foundation
import SwiftUI
import Combine
import SwiftData
import os.log

@MainActor
@Observable
final class NovelStore {
    static let shared = NovelStore()

    var recomNovels: [Novel] = []
    var followingNovels: [Novel] = []
    var bookmarkNovels: [Novel] = []

    var dailyRankingNovels: [Novel] = []
    var dailyMaleRankingNovels: [Novel] = []
    var dailyFemaleRankingNovels: [Novel] = []
    var weeklyRankingNovels: [Novel] = []

    var isLoadingRecom = false
    var isLoadingFollowing = false
    var isLoadingBookmark = false
    var isLoadingRanking = false

    var nextUrlRecom: String?
    var nextUrlFollowing: String?
    var nextUrlBookmark: String?
    var nextUrlDailyRanking: String?
    var nextUrlDailyMaleRanking: String?
    var nextUrlDailyFemaleRanking: String?
    var nextUrlWeeklyRanking: String?

    private var loadingNextUrlRecom: String?
    private var loadingNextUrlFollowing: String?
    private var loadingNextUrlBookmark: String?
    private var loadingNextUrlDailyRanking: String?
    private var loadingNextUrlDailyMaleRanking: String?
    private var loadingNextUrlDailyFemaleRanking: String?
    private var loadingNextUrlWeeklyRanking: String?

    private let api = PixivAPI.shared
    private let cache: CacheStorageProtocol
    private let authSession: AuthSessionProtocol
    private let settings: AppSettingsProtocol
    private let dataContainer = DataContainer.shared
    private let expiration: CacheExpiration = .minutes(5)
    private var requestGeneration: UInt = 0
    @ObservationIgnored private var bookmarkGeneration: UInt = 0
    @ObservationIgnored private var homeLoad: (task: Task<Void, Never>, forced: Bool)?

    init(
        authSession: AuthSessionProtocol = AccountStore.shared,
        settings: AppSettingsProtocol = UserSettingStore.shared,
        cache: CacheStorageProtocol = CacheManager.shared
    ) {
        self.authSession = authSession
        self.settings = settings
        self.cache = cache
        NotificationCenter.default.addObserver(
            forName: .accountDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clearMemoryCache()
            }
        }
    }

    private let maxGlanceHistoryCount = 100

    private var currentUserId: String {
        authSession.currentUserId
    }

    var cacheKeyRecom: String { "novel_recom_\(currentUserId)" }
    var cacheKeyDailyRanking: String { "novel_ranking_daily" }
    var cacheKeyDailyMaleRanking: String { "novel_ranking_daily_male" }
    var cacheKeyDailyFemaleRanking: String { "novel_ranking_daily_female" }
    var cacheKeyWeeklyRanking: String { "novel_ranking_weekly" }

    /// 清空内存缓存
    func clearMemoryCache() {
        requestGeneration &+= 1
        homeLoad?.task.cancel()
        homeLoad = nil
        self.recomNovels = []
        self.followingNovels = []
        self.bookmarkNovels = []
        self.dailyRankingNovels = []
        self.dailyMaleRankingNovels = []
        self.dailyFemaleRankingNovels = []
        self.weeklyRankingNovels = []
        self.nextUrlRecom = nil
        self.nextUrlFollowing = nil
        self.nextUrlBookmark = nil
        self.nextUrlDailyRanking = nil
        self.nextUrlDailyMaleRanking = nil
        self.nextUrlDailyFemaleRanking = nil
        self.nextUrlWeeklyRanking = nil
        self.isLoadingRecom = false
        self.isLoadingFollowing = false
        self.isLoadingBookmark = false
        self.isLoadingRanking = false
        self.loadingNextUrlRecom = nil
        self.loadingNextUrlFollowing = nil
        self.loadingNextUrlBookmark = nil
        self.loadingNextUrlDailyRanking = nil
        self.loadingNextUrlDailyMaleRanking = nil
        self.loadingNextUrlDailyFemaleRanking = nil
        self.loadingNextUrlWeeklyRanking = nil
    }

    static func invalidateBookmarkCaches(for userId: String) {
        guard !userId.isEmpty else { return }
        for restrict in ["public", "private"] {
            CacheManager.shared.remove(forKey: "novel_bookmark_\(userId)_\(restrict)")
        }
    }

    func loadAll(forceRefresh: Bool = false) async {
        let previous = homeLoad
        if let previous, previous.forced || !forceRefresh {
            await previous.task.value
            return
        }

        let userId = currentUserId
        let generation = requestGeneration
        let account = authSession.accountGeneration
        let task = Task {
            defer {
                if generation == requestGeneration, homeLoad?.forced == forceRefresh {
                    homeLoad = nil
                }
            }
            await previous?.task.value
            guard isCurrentRequest(generation: generation, accountGeneration: account, userId: userId) else { return }
            async let recommended: Void = loadRecommended(forceRefresh: forceRefresh)
            async let following: Void = loadFollowing(userId: userId, forceRefresh: forceRefresh)
            async let bookmarks: Void = loadBookmarks(userId: userId, forceRefresh: forceRefresh)
            async let ranking: Void = loadDailyRanking(forceRefresh: forceRefresh)
            _ = await (recommended, following, bookmarks, ranking)
        }
        homeLoad = (task, forceRefresh)
        await task.value
    }

    // MARK: - 推荐

    func loadRecommended(forceRefresh: Bool = false) async {
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId
        let requestCacheKey = cacheKeyRecom

        guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }

        if !forceRefresh, let cached: NovelResponse = cache.get(forKey: requestCacheKey) {
            self.recomNovels = cached.novels
            self.nextUrlRecom = cached.nextUrl
            return
        }

        guard !isLoadingRecom else { return }
        isLoadingRecom = true
        defer {
            if isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) {
                isLoadingRecom = false
            }
        }

        do {
            let result = try await api.novelAPI.getRecommendedNovels()
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            self.recomNovels = result.novels
            self.nextUrlRecom = result.nextUrl
            cache.set(NovelResponse(novels: result.novels, nextUrl: result.nextUrl), forKey: requestCacheKey, expiration: expiration)
        } catch {
            AppLog.novel.error("Failed to load recommended novels: \(error)")
        }
    }

    func loadMoreRecom() async {
        guard let nextUrl = nextUrlRecom, !isLoadingRecom else { return }
        if nextUrl == loadingNextUrlRecom { return }

        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId

        loadingNextUrlRecom = nextUrl
        isLoadingRecom = true
        defer {
            if isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) {
                isLoadingRecom = false
            }
        }

        do {
            let result = try await api.novelAPI.getNovelsByURL(nextUrl)
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else {
                loadingNextUrlRecom = nil
                return
            }
            self.recomNovels.append(contentsOf: result.novels)
            self.nextUrlRecom = result.nextUrl
            loadingNextUrlRecom = nil
        } catch {
            loadingNextUrlRecom = nil
        }
    }

    // MARK: - 关注新作

    func loadFollowing(userId: String, restrict: String = "public", forceRefresh: Bool = false) async {
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = userId.isEmpty ? authSession.currentUserId : userId
        let cacheKey = "novel_following_\(requestUserId)_\(restrict)"

        guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }

        if !forceRefresh, let cached: NovelResponse = cache.get(forKey: cacheKey) {
            self.followingNovels = cached.novels
            self.nextUrlFollowing = cached.nextUrl
            return
        }

        guard !isLoadingFollowing else { return }
        isLoadingFollowing = true
        defer {
            if isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) {
                isLoadingFollowing = false
            }
        }

        do {
            let result = try await api.novelAPI.getFollowingNovels(restrict: restrict)
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            self.followingNovels = result.novels
            self.nextUrlFollowing = result.nextUrl
            cache.set(NovelResponse(novels: result.novels, nextUrl: result.nextUrl), forKey: cacheKey, expiration: expiration)
        } catch {
            AppLog.novel.error("Failed to load following novels: \(error)")
        }
    }

    func loadMoreFollowing() async {
        guard let nextUrl = nextUrlFollowing, !isLoadingFollowing else { return }
        if nextUrl == loadingNextUrlFollowing { return }

        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId

        loadingNextUrlFollowing = nextUrl
        isLoadingFollowing = true
        defer {
            if isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) {
                isLoadingFollowing = false
            }
        }

        do {
            let result = try await api.novelAPI.getNovelsByURL(nextUrl)
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else {
                loadingNextUrlFollowing = nil
                return
            }
            self.followingNovels.append(contentsOf: result.novels)
            self.nextUrlFollowing = result.nextUrl
            loadingNextUrlFollowing = nil
        } catch {
            loadingNextUrlFollowing = nil
        }
    }

    // MARK: - 收藏

    func loadBookmarks(userId: String, restrict: String = "public", forceRefresh: Bool = false) async {
        let requestGeneration = self.requestGeneration
        let bookmarks = bookmarkGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = userId
        let cacheKey = "novel_bookmark_\(userId)_\(restrict)"

        guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }

        if !forceRefresh, let cached: NovelResponse = cache.get(forKey: cacheKey) {
            self.bookmarkNovels = cached.novels
            self.nextUrlBookmark = cached.nextUrl
            return
        }

        guard !isLoadingBookmark else { return }
        isLoadingBookmark = true
        defer {
            if bookmarks == bookmarkGeneration, requestGeneration == self.requestGeneration {
                isLoadingBookmark = false
            }
        }

        do {
            let result = try await api.novelAPI.getUserBookmarkNovels(userId: Int(userId) ?? 0, restrict: restrict)
            guard bookmarks == bookmarkGeneration else { return }
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            self.bookmarkNovels = result.novels
            self.nextUrlBookmark = result.nextUrl
            cache.set(NovelResponse(novels: result.novels, nextUrl: result.nextUrl), forKey: cacheKey, expiration: expiration)
        } catch {
            AppLog.novel.error("Failed to load bookmark novels: \(error)")
        }
    }

    func removeBookmark(novelId: Int) {
        bookmarkGeneration &+= 1
        loadingNextUrlBookmark = nil
        isLoadingBookmark = false
        bookmarkNovels.removeAll { $0.id == novelId }
        Self.invalidateBookmarkCaches(for: currentUserId)
    }

    func loadMoreBookmarks() async {
        guard let nextUrl = nextUrlBookmark, !isLoadingBookmark else { return }
        if nextUrl == loadingNextUrlBookmark { return }

        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId

        let bookmarks = bookmarkGeneration
        loadingNextUrlBookmark = nextUrl
        isLoadingBookmark = true
        defer {
            if bookmarks == bookmarkGeneration, requestGeneration == self.requestGeneration {
                isLoadingBookmark = false
                loadingNextUrlBookmark = nil
            }
        }

        do {
            let result = try await api.novelAPI.getNovelsByURL(nextUrl)
            guard bookmarks == bookmarkGeneration,
                  isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            self.bookmarkNovels.append(contentsOf: result.novels)
            self.nextUrlBookmark = result.nextUrl
        } catch {
            AppLog.novel.error("Failed to load more bookmark novels: \(error)")
        }
    }

    // MARK: - 收藏操作

    func toggleBookmark(_ novel: Novel) async {
        let wasBookmarked = novel.isBookmarked
        let novelId = novel.id
        let defaultRestrict = settings.defaultPrivateLike ? "private" : "public"
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId

        var updatedNovel = novel
        updatedNovel.isBookmarked = !wasBookmarked
        updatedNovel.totalBookmarks = wasBookmarked ? novel.totalBookmarks - 1 : novel.totalBookmarks + 1
        updatedNovel.bookmarkRestrict = wasBookmarked ? nil : defaultRestrict

        updateNovelInLists(updatedNovel)

        do {
            if wasBookmarked {
                try await PixivAPI.shared.novelAPI.unbookmarkNovel(novelId: novelId)
            } else {
                try await PixivAPI.shared.novelAPI.bookmarkNovel(novelId: novelId, restrict: defaultRestrict)
            }
            if wasBookmarked {
                guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else {
                    return
                }
                removeBookmark(novelId: novelId)
            } else {
                Self.invalidateBookmarkCaches(for: requestUserId)
            }
        } catch {
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else {
                return
            }
            await MainActor.run {
                var rollbackNovel = novel
                rollbackNovel.isBookmarked = wasBookmarked
                rollbackNovel.totalBookmarks = novel.totalBookmarks
                rollbackNovel.bookmarkRestrict = novel.bookmarkRestrict
                updateNovelInLists(rollbackNovel)
            }
        }
    }

    private func updateNovelInLists(_ novel: Novel) {
        if let index = recomNovels.firstIndex(where: { $0.id == novel.id }) {
            recomNovels[index] = novel
        }
        if let index = followingNovels.firstIndex(where: { $0.id == novel.id }) {
            followingNovels[index] = novel
        }
        if let index = bookmarkNovels.firstIndex(where: { $0.id == novel.id }) {
            bookmarkNovels[index] = novel
        }
    }

    // MARK: - 按类型加载

    struct LoadResult {
        var novels: [Novel]
        var nextUrl: String?
    }

    func load(listType: NovelListType, restrict: String = "public", forceRefresh: Bool = false) async -> LoadResult {
        switch listType {
        case .recommend:
            await loadRecommended(forceRefresh: forceRefresh)
            return LoadResult(novels: recomNovels, nextUrl: nextUrlRecom)
        case .following:
            await loadFollowing(userId: authSession.currentUserId, restrict: restrict, forceRefresh: forceRefresh)
            return LoadResult(novels: followingNovels, nextUrl: nextUrlFollowing)
        case .bookmarks(let userId, _):
            await loadBookmarks(userId: userId, restrict: restrict, forceRefresh: forceRefresh)
            return LoadResult(novels: bookmarkNovels, nextUrl: nextUrlBookmark)
        }
    }

    func loadMore(listType: NovelListType, url: String) async -> LoadResult {
        let requestGeneration = self.requestGeneration
        let bookmarks = bookmarkGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId

        do {
            let result = try await api.novelAPI.getNovelsByURL(url)
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else {
                return LoadResult(novels: [], nextUrl: nil)
            }
            switch listType {
            case .recommend:
                recomNovels.append(contentsOf: result.novels)
                nextUrlRecom = result.nextUrl
                return LoadResult(novels: result.novels, nextUrl: result.nextUrl)
            case .following:
                followingNovels.append(contentsOf: result.novels)
                nextUrlFollowing = result.nextUrl
                return LoadResult(novels: result.novels, nextUrl: result.nextUrl)
            case .bookmarks:
                guard bookmarks == bookmarkGeneration else { return LoadResult(novels: [], nextUrl: nil) }
                bookmarkNovels.append(contentsOf: result.novels)
                nextUrlBookmark = result.nextUrl
                return LoadResult(novels: result.novels, nextUrl: result.nextUrl)
            }
        } catch {
            return LoadResult(novels: [], nextUrl: nil)
        }
    }

    func fetchListPage(listType: NovelListType, restrict: String, forceRefresh: Bool) async throws -> LoadResult {
        let key: String
        switch listType {
        case .recommend: key = cacheKeyRecom
        case .following: key = "novel_following_\(currentUserId)_\(restrict)"
        case .bookmarks(let userId, _): key = "novel_bookmark_\(userId)_\(restrict)"
        }
        if !forceRefresh, let cached: NovelResponse = cache.get(forKey: key) {
            return LoadResult(novels: cached.novels, nextUrl: cached.nextUrl)
        }
        let response: NovelResponse
        switch listType {
        case .recommend: response = try await api.novelAPI.getRecommendedNovels()
        case .following: response = try await api.novelAPI.getFollowingNovels(restrict: restrict)
        case .bookmarks(let userId, _): response = try await api.novelAPI.getUserBookmarkNovels(userId: Int(userId) ?? 0, restrict: restrict)
        }
        return LoadResult(novels: response.novels, nextUrl: response.nextUrl)
    }

    func cacheListPage(_ result: LoadResult, listType: NovelListType, restrict: String) {
        let key: String
        switch listType {
        case .recommend: key = cacheKeyRecom
        case .following: key = "novel_following_\(currentUserId)_\(restrict)"
        case .bookmarks(let userId, _): key = "novel_bookmark_\(userId)_\(restrict)"
        }
        cache.set(NovelResponse(novels: result.novels, nextUrl: result.nextUrl), forKey: key, expiration: expiration)
    }

    func fetchListPage(url: String) async throws -> LoadResult {
        let response = try await api.novelAPI.getNovelsByURL(url)
        return LoadResult(novels: response.novels, nextUrl: response.nextUrl)
    }

    func fetchRankingPage(mode: NovelRankingMode, url: String? = nil, forceRefresh: Bool = false) async throws -> NovelRankingResponse {
        if let url {
            let result = try await api.novelAPI.getNovelRankingByURL(url)
            return NovelRankingResponse(novels: result.novels, nextUrl: result.nextUrl)
        }
        let key: String
        switch mode {
        case .day: key = cacheKeyDailyRanking
        case .dayMale: key = cacheKeyDailyMaleRanking
        case .dayFemale: key = cacheKeyDailyFemaleRanking
        case .week: key = cacheKeyWeeklyRanking
        }
        if !forceRefresh, let cached: NovelRankingResponse = cache.get(forKey: key) { return cached }
        let result = try await api.novelAPI.getNovelRanking(mode: mode.rawValue)
        return result
    }

    func cacheRankingPage(_ result: NovelRankingResponse, mode: NovelRankingMode) {
        let key: String
        switch mode {
        case .day: key = cacheKeyDailyRanking
        case .dayMale: key = cacheKeyDailyMaleRanking
        case .dayFemale: key = cacheKeyDailyFemaleRanking
        case .week: key = cacheKeyWeeklyRanking
        }
        cache.set(result, forKey: key, expiration: expiration)
    }

    // MARK: - 排行榜

    func loadDailyRanking(forceRefresh: Bool = false) async {
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId
        if !forceRefresh, let cached: NovelRankingResponse = cache.get(forKey: cacheKeyDailyRanking) {
            self.dailyRankingNovels = cached.novels
            self.nextUrlDailyRanking = cached.nextUrl
            return
        }

        guard !isLoadingRanking else { return }
        isLoadingRanking = true
        defer {
            if isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) {
                isLoadingRanking = false
            }
        }

        do {
            let result = try await api.novelAPI.getNovelRanking(mode: NovelRankingMode.day.rawValue)
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            self.dailyRankingNovels = result.novels
            self.nextUrlDailyRanking = result.nextUrl
            cache.set(NovelRankingResponse(novels: result.novels, nextUrl: result.nextUrl), forKey: cacheKeyDailyRanking, expiration: expiration)
        } catch {
            AppLog.novel.error("Failed to load daily ranking novels: \(error)")
        }
    }

    func loadDailyMaleRanking(forceRefresh: Bool = false) async {
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId
        if !forceRefresh, let cached: NovelRankingResponse = cache.get(forKey: cacheKeyDailyMaleRanking) {
            self.dailyMaleRankingNovels = cached.novels
            self.nextUrlDailyMaleRanking = cached.nextUrl
            return
        }

        guard !isLoadingRanking else { return }
        isLoadingRanking = true
        defer {
            if isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) {
                isLoadingRanking = false
            }
        }

        do {
            let result = try await api.novelAPI.getNovelRanking(mode: NovelRankingMode.dayMale.rawValue)
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            self.dailyMaleRankingNovels = result.novels
            self.nextUrlDailyMaleRanking = result.nextUrl
            cache.set(NovelRankingResponse(novels: result.novels, nextUrl: result.nextUrl), forKey: cacheKeyDailyMaleRanking, expiration: expiration)
        } catch {
            AppLog.novel.error("Failed to load daily male ranking novels: \(error)")
        }
    }

    func loadDailyFemaleRanking(forceRefresh: Bool = false) async {
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId
        if !forceRefresh, let cached: NovelRankingResponse = cache.get(forKey: cacheKeyDailyFemaleRanking) {
            self.dailyFemaleRankingNovels = cached.novels
            self.nextUrlDailyFemaleRanking = cached.nextUrl
            return
        }

        guard !isLoadingRanking else { return }
        isLoadingRanking = true
        defer {
            if isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) {
                isLoadingRanking = false
            }
        }

        do {
            let result = try await api.novelAPI.getNovelRanking(mode: NovelRankingMode.dayFemale.rawValue)
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            self.dailyFemaleRankingNovels = result.novels
            self.nextUrlDailyFemaleRanking = result.nextUrl
            cache.set(NovelRankingResponse(novels: result.novels, nextUrl: result.nextUrl), forKey: cacheKeyDailyFemaleRanking, expiration: expiration)
        } catch {
            AppLog.novel.error("Failed to load daily female ranking novels: \(error)")
        }
    }

    func loadWeeklyRanking(forceRefresh: Bool = false) async {
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId
        if !forceRefresh, let cached: NovelRankingResponse = cache.get(forKey: cacheKeyWeeklyRanking) {
            self.weeklyRankingNovels = cached.novels
            self.nextUrlWeeklyRanking = cached.nextUrl
            return
        }

        guard !isLoadingRanking else { return }
        isLoadingRanking = true
        defer {
            if isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) {
                isLoadingRanking = false
            }
        }

        do {
            let result = try await api.novelAPI.getNovelRanking(mode: NovelRankingMode.week.rawValue)
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            self.weeklyRankingNovels = result.novels
            self.nextUrlWeeklyRanking = result.nextUrl
            cache.set(NovelRankingResponse(novels: result.novels, nextUrl: result.nextUrl), forKey: cacheKeyWeeklyRanking, expiration: expiration)
        } catch {
            AppLog.novel.error("Failed to load weekly ranking novels: \(error)")
        }
    }

    func loadAllRankings(forceRefresh: Bool = false) async {
        await loadDailyRanking(forceRefresh: forceRefresh)
        await loadDailyMaleRanking(forceRefresh: forceRefresh)
        await loadDailyFemaleRanking(forceRefresh: forceRefresh)
        await loadWeeklyRanking(forceRefresh: forceRefresh)
    }

    func loadMoreRanking(mode: NovelRankingMode) async {
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId
        var nextUrl: String?

        switch mode {
        case .day:
            nextUrl = nextUrlDailyRanking
        case .dayMale:
            nextUrl = nextUrlDailyMaleRanking
        case .dayFemale:
            nextUrl = nextUrlDailyFemaleRanking
        case .week:
            nextUrl = nextUrlWeeklyRanking
        }

        guard let url = nextUrl, !isLoadingRanking else { return }

        switch mode {
        case .day:
            if url == loadingNextUrlDailyRanking { return }
            loadingNextUrlDailyRanking = url
        case .dayMale:
            if url == loadingNextUrlDailyMaleRanking { return }
            loadingNextUrlDailyMaleRanking = url
        case .dayFemale:
            if url == loadingNextUrlDailyFemaleRanking { return }
            loadingNextUrlDailyFemaleRanking = url
        case .week:
            if url == loadingNextUrlWeeklyRanking { return }
            loadingNextUrlWeeklyRanking = url
        }

        isLoadingRanking = true
        defer {
            if isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) {
                isLoadingRanking = false
            }
        }

        do {
            let result = try await api.novelAPI.getNovelRankingByURL(url)
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else {
                clearLoadingNextUrl(for: mode)
                return
            }
            switch mode {
            case .day:
                self.dailyRankingNovels.append(contentsOf: result.novels)
                self.nextUrlDailyRanking = result.nextUrl
                loadingNextUrlDailyRanking = nil
            case .dayMale:
                self.dailyMaleRankingNovels.append(contentsOf: result.novels)
                self.nextUrlDailyMaleRanking = result.nextUrl
                loadingNextUrlDailyMaleRanking = nil
            case .dayFemale:
                self.dailyFemaleRankingNovels.append(contentsOf: result.novels)
                self.nextUrlDailyFemaleRanking = result.nextUrl
                loadingNextUrlDailyFemaleRanking = nil
            case .week:
                self.weeklyRankingNovels.append(contentsOf: result.novels)
                self.nextUrlWeeklyRanking = result.nextUrl
                loadingNextUrlWeeklyRanking = nil
            }
        } catch {
            clearLoadingNextUrl(for: mode)
        }
    }

    private func clearLoadingNextUrl(for mode: NovelRankingMode) {
        switch mode {
        case .day:
            loadingNextUrlDailyRanking = nil
        case .dayMale:
            loadingNextUrlDailyMaleRanking = nil
        case .dayFemale:
            loadingNextUrlDailyFemaleRanking = nil
        case .week:
            loadingNextUrlWeeklyRanking = nil
        }
    }
    func novels(for mode: NovelRankingMode) -> [Novel] {
        switch mode {
        case .day:
            return dailyRankingNovels
        case .dayMale:
            return dailyMaleRankingNovels
        case .dayFemale:
            return dailyFemaleRankingNovels
        case .week:
            return weeklyRankingNovels
        }
    }

    // MARK: - 浏览历史

    func recordGlance(_ novelId: Int, novel: Novel? = nil) throws {
        AppLog.novel.debug("recordGlance: novelId=\(novelId, privacy: .public)")
        let context = dataContainer.mainContext
        let uid = currentUserId

        let descriptor = FetchDescriptor<GlanceNovelPersist>(
            predicate: #Predicate { $0.novelId == novelId && $0.ownerId == uid }
        )
        if let existing = try context.fetch(descriptor).first {
            AppLog.novel.debug("recordGlance: found existing, deleting")
            context.delete(existing)
            try context.save()
        }

        let glance = GlanceNovelPersist(novelId: novelId, ownerId: uid)
        context.insert(glance)

        if let novel = novel {
            try? saveNovelToCache(novel)
        }

        try enforceGlanceHistoryLimit(context: context)
        try context.save()
        AppLog.novel.info("recordGlance: success")
    }

    private func saveNovelToCache(_ novel: Novel) throws {
        let context = dataContainer.mainContext
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(novel) else { return }
        let uid = currentUserId
        let id = novel.id

        let descriptor = FetchDescriptor<CachedNovel>(
            predicate: #Predicate { $0.id == id && $0.ownerId == uid }
        )
        if let existing = try context.fetch(descriptor).first {
            existing.data = data
        } else {
            let cached = CachedNovel(id: novel.id, ownerId: uid)
            cached.data = data
            context.insert(cached)
        }
        try context.save()
    }

    func getNovel(_ id: Int) throws -> Novel? {
        let context = dataContainer.mainContext
        let uid = currentUserId
        let descriptor = FetchDescriptor<CachedNovel>(
            predicate: #Predicate { $0.id == id && $0.ownerId == uid }
        )
        guard let cached = try context.fetch(descriptor).first,
              let data = cached.data else {
            return nil
        }
        let decoder = JSONDecoder()
        return try? decoder.decode(Novel.self, from: data)
    }

    func getNovels(_ ids: [Int]) throws -> [Novel] {
        let context = dataContainer.mainContext
        let uid = currentUserId
        let descriptor = FetchDescriptor<CachedNovel>(
            predicate: #Predicate { ids.contains($0.id) && $0.ownerId == uid }
        )
        let cachedNovels = try context.fetch(descriptor)
        let decoder = JSONDecoder()
        return cachedNovels.compactMap { cached in
            guard let data = cached.data else { return nil }
            return try? decoder.decode(Novel.self, from: data)
        }
    }

    private func enforceGlanceHistoryLimit(context: ModelContext) throws {
        let uid = currentUserId
        var descriptor = FetchDescriptor<GlanceNovelPersist>(
            predicate: #Predicate { $0.ownerId == uid }
        )
        descriptor.sortBy = [SortDescriptor(\.viewedAt, order: .reverse)]
        let allHistory = try context.fetch(descriptor)

        if allHistory.count > maxGlanceHistoryCount {
            let toDelete = Array(allHistory.dropFirst(maxGlanceHistoryCount))
            for item in toDelete {
                context.delete(item)
            }
        }
    }

    func getGlanceHistoryIds(limit: Int = 100) throws -> [Int] {
        let history = try getGlanceHistory(limit: limit)
        AppLog.novel.debug("getGlanceHistoryIds: count=\(history.count), ids=\(history.map { $0.novelId })")
        return history.map { $0.novelId }
    }

    func getGlanceHistory(limit: Int = 100) throws -> [GlanceNovelPersist] {
        let context = dataContainer.mainContext
        let uid = currentUserId
        var descriptor = FetchDescriptor<GlanceNovelPersist>(
            predicate: #Predicate { $0.ownerId == uid }
        )
        descriptor.fetchLimit = limit
        descriptor.sortBy = [SortDescriptor(\.viewedAt, order: .reverse)]
        let result = try context.fetch(descriptor)
        AppLog.novel.debug("getGlanceHistory: fetched \(result.count) items")
        return result
    }

    func clearGlanceHistory() throws {
        let context = dataContainer.mainContext
        let uid = currentUserId
        try context.delete(model: GlanceNovelPersist.self, where: #Predicate { $0.ownerId == uid })
        try context.save()
    }

    private func isCurrentRequest(generation: UInt, accountGeneration: UInt, userId: String) -> Bool {
        self.requestGeneration == generation &&
            authSession.accountGeneration == accountGeneration &&
            authSession.currentUserId == userId
    }
}
