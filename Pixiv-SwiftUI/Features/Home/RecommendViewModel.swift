import Foundation

@MainActor
@Observable
final class RecommendViewModel {
    private(set) var illusts: [Illusts] = []
    private(set) var filteredIllusts: [Illusts] = []
    private(set) var revision: UInt = 0
    private var blurredIDs = Set<Int>()
    @ObservationIgnored private var knownIDs = Set<Int>()
    private(set) var loaded = false
    var contentType: TypeFilterButton.ContentType = .illust
    let pagination = FeedPagination<String>()
    let recommendedUsersStore = RecommendedUsersStore()
    let searchStore = SearchStore.shared

    private let cache: CacheStorageProtocol
    private let settingStore: UserSettingStore
    private let accountStore: AccountStore
    private let expiration: CacheExpiration = .minutes(5)

    init(settingStore: UserSettingStore = .shared, accountStore: AccountStore = .shared,
         cache: CacheStorageProtocol = CacheManager.shared) {
        self.settingStore = settingStore
        self.accountStore = accountStore
        self.cache = cache
    }

    var isLoggedIn: Bool { accountStore.isLoggedIn }
    var hasMoreData: Bool { pagination.next != nil }

    private var cacheKey: String {
        let source = isLoggedIn ? "recommend_\(accountStore.currentUserId)" : "walkthrough"
        return "\(source)_\(contentType == .manga ? "manga" : "illust")_0"
    }

    func loadInitialIfNeeded() async {
        guard !loaded, !pagination.isLoading else { return }
        await loadAll(refresh: false)
    }

    func refreshAll() async {
        await loadAll(refresh: true)
    }

    private func loadAll(refresh: Bool) async {
        guard isLoggedIn else {
            await loadFirstPage(refresh: refresh)
            return
        }
        async let works: Void = loadFirstPage(refresh: refresh)
        async let users: Void = recommendedUsersStore.fetchUsers(forceRefresh: refresh)
        async let tags: Void = accountStore.isWebLoggedIn ? searchStore.fetchRecommendedTags(forceRefresh: refresh) : ()
        _ = await (works, users, tags)
    }

    func reset() {
        pagination.reset()
        loaded = false
        replaceIllusts(with: [])
    }

    func loadFirstPage(refresh: Bool) async {
        let key = cacheKey
        let token = pagination.beginRefresh()
        let generation = accountStore.accountGeneration
        do {
            if !refresh, let cached: ([Illusts], String?) = cache.get(forKey: key) {
                replaceIllusts(with: cached.0)
                loaded = true
                pagination.succeed(token, next: cached.1, added: filteredIllusts.count)
                return
            }
            let result = try await fetchPage(cursor: nil)
            guard generation == accountStore.accountGeneration, key == cacheKey, pagination.isCurrent(token) else { return }
            try Task.checkCancellation()
            replaceIllusts(with: result.illusts)
            loaded = true
            cache.set((illusts, result.nextUrl), forKey: key, expiration: expiration)
            pagination.succeed(token, next: result.nextUrl, added: filteredIllusts.count)
        } catch {
            pagination.fail(token, error: error)
        }
    }

    func loadMoreData(manual: Bool = false) async {
        guard let url = pagination.next, let token = pagination.beginAppend(manual: manual) else { return }
        let generation = accountStore.accountGeneration
        let type = contentType
        do {
            let result = try await fetchPage(cursor: url)
            guard generation == accountStore.accountGeneration, type == contentType, pagination.isCurrent(token) else { return }
            try Task.checkCancellation()
            let additions = result.illusts.filter { knownIDs.insert($0.id).inserted }
            illusts.append(contentsOf: additions)
            let visible = filteredProjection(from: additions)
            if !visible.isEmpty {
                filteredIllusts.append(contentsOf: visible)
                blurredIDs.formUnion(blurredIllustIDs(in: visible))
            }
            pagination.succeed(token, next: result.nextUrl, added: visible.count)
        } catch {
            pagination.fail(token, error: error)
        }
    }

    private func fetchPage(cursor: String?) async throws -> (illusts: [Illusts], nextUrl: String?) {
        if let cursor {
            if isLoggedIn { return try await PixivAPI.shared.illustAPI.getIllustsByURL(cursor) }
            return try await WalkthroughAPI().getWalkthroughIllustsByURL(cursor)
        }
        if contentType == .manga {
            if isLoggedIn { return try await PixivAPI.shared.mangaAPI.getRecommendedManga() }
            return try await PixivAPI.shared.mangaAPI.getRecommendedMangaNoLogin()
        }
        if isLoggedIn { return try await PixivAPI.shared.illustAPI.getRecommendedIllusts() }
        return try await WalkthroughAPI().getWalkthroughIllusts()
    }

    func shouldBlur(for illust: Illusts) -> Bool {
        blurredIDs.contains(illust.id)
    }

    func recalculateFilteredIllusts() {
        revision &+= 1
        filteredIllusts = filteredProjection(from: illusts)
        blurredIDs = blurredIllustIDs(in: filteredIllusts)
    }

    private func filteredProjection(from source: [Illusts]) -> [Illusts] {
        let base = settingStore.filterIllusts(source)
        return contentType == .illust ? base.filter { $0.type != "manga" } : base
    }

    private func blurredIllustIDs(in items: [Illusts]) -> Set<Int> {
        let settings = settingStore.userSetting
        return Set(items.lazy.filter { settings.shouldBlurIllust($0) }.map(\.id))
    }

    private func replaceIllusts(with items: [Illusts]) {
        knownIDs.removeAll(keepingCapacity: true)
        knownIDs.reserveCapacity(items.count)
        illusts = items.filter { knownIDs.insert($0.id).inserted }
        recalculateFilteredIllusts()
    }
}
