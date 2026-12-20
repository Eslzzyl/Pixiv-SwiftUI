import Foundation
import os.log

@MainActor
@Observable
final class RecommendViewModel {
    private(set) var illusts: [Illusts] = []
    private(set) var filteredIllusts: [Illusts] = []
    private var blurredIDs = Set<Int>()
    @ObservationIgnored private var knownIDs = Set<Int>()
    var isLoading = true
    var nextUrl: String?
    var hasMoreData = true
    var error: String?
    var contentType: TypeFilterButton.ContentType = .illust

    let recommendedUsersStore = RecommendedUsersStore()
    let searchStore = SearchStore.shared

    var showToast: ((String) -> Void)?

    @ObservationIgnored private let cache: CacheStorageProtocol
    @ObservationIgnored private let settingStore: UserSettingStore
    @ObservationIgnored private let accountStore: AccountStore
    @ObservationIgnored private let expiration: CacheExpiration = .minutes(5)
    @ObservationIgnored private var requestGeneration: UInt = 0

    init(
        settingStore: UserSettingStore = .shared,
        accountStore: AccountStore = .shared,
        cache: CacheStorageProtocol = CacheManager.shared
    ) {
        self.settingStore = settingStore
        self.accountStore = accountStore
        self.cache = cache
    }

    // MARK: - Computed

    var isLoggedIn: Bool {
        accountStore.isLoggedIn
    }

    var cacheKey: String {
        let typeSuffix = contentType == .manga ? "_manga" : "_illust"
        return isLoggedIn ? "recommend\(typeSuffix)_0" : "walkthrough\(typeSuffix)_0"
    }

    // MARK: - Filtered Results

    func recalculateFilteredIllusts() {
        let nextFilteredIllusts = filteredProjection(from: illusts)
        if filteredIllusts != nextFilteredIllusts {
            filteredIllusts = nextFilteredIllusts
        }

        let nextBlurredIDs = blurredIllustIDs(in: nextFilteredIllusts)
        if blurredIDs != nextBlurredIDs { blurredIDs = nextBlurredIDs }
    }

    func shouldBlur(for illust: Illusts) -> Bool {
        blurredIDs.contains(illust.id)
    }

    // MARK: - Cache

    func loadCachedData() {
        error = nil
        if let cached: ([Illusts], String?) = cache.get(forKey: cacheKey) {
            replaceIllusts(with: cached.0)
            nextUrl = cached.1
            hasMoreData = cached.1 != nil
            isLoading = false
        } else {
            isLoading = true
        }
    }

    // MARK: - Refresh

    func refreshAll() async {
        if isLoggedIn {
            async let illustsTask = refreshIllusts(forceRefresh: true)
            async let usersTask = recommendedUsersStore.refreshUsers()
            async let tagsTask: Void = accountStore.isWebLoggedIn ? searchStore.fetchRecommendedTags(forceRefresh: true) : ()
            async let minDuration: Void = Task.sleep(for: .milliseconds(500))
            _ = try? await (illustsTask, usersTask, tagsTask, minDuration)
        } else {
            async let illustsTask = refreshIllusts(forceRefresh: true)
            async let minDuration: Void = Task.sleep(for: .milliseconds(500))
            _ = try? await (illustsTask, minDuration)
        }
    }

    func refreshIllusts(forceRefresh: Bool = true) async {
        let requestGeneration = accountStore.accountGeneration
        let requestUserId = accountStore.currentUserId
        let requestIsLoggedIn = accountStore.isLoggedIn
        let requestContentType = contentType
        let requestCacheKey = requestIsLoggedIn
            ? "recommend\(requestContentType == .manga ? "_manga" : "_illust")_0"
            : "walkthrough\(requestContentType == .manga ? "_manga" : "_illust")_0"

        self.requestGeneration = requestGeneration
        error = nil
        isLoading = true

        do {
            let result: (illusts: [Illusts], nextUrl: String?)

            if !forceRefresh, let cached: ([Illusts], String?) = cache.get(forKey: requestCacheKey) {
                result = cached
            } else {
                if requestContentType == .manga {
                    if requestIsLoggedIn {
                        result = try await PixivAPI.shared.mangaAPI.getRecommendedManga()
                    } else {
                        result = try await PixivAPI.shared.mangaAPI.getRecommendedMangaNoLogin()
                    }
                } else {
                    if requestIsLoggedIn {
                        result = try await PixivAPI.shared.illustAPI.getRecommendedIllusts()
                    } else {
                        result = try await WalkthroughAPI().getWalkthroughIllusts()
                    }
                }
            }

            await MainActor.run {
                guard self.isCurrentRequest(
                    generation: requestGeneration,
                    userId: requestUserId,
                    isLoggedIn: requestIsLoggedIn,
                    contentType: requestContentType
                ) else { return }

                replaceIllusts(with: result.illusts)
                nextUrl = result.nextUrl
                hasMoreData = result.nextUrl != nil
                isLoading = false

                cache.set((illusts, result.nextUrl), forKey: requestCacheKey, expiration: expiration)
                ImageURLHelper.prefetchImages(from: illusts, quality: settingStore.userSetting.feedPreviewQuality, offset: 6)
            }
        } catch {
            await MainActor.run {
                guard self.isCurrentRequest(
                    generation: requestGeneration,
                    userId: requestUserId,
                    isLoggedIn: requestIsLoggedIn,
                    contentType: requestContentType
                ) else { return }

                if error is CancellationError {
                    isLoading = false
                    return
                }

                self.error = "刷新失败: \(error.localizedDescription)"
                isLoading = false
            }
        }
    }

    // MARK: - Load More

    func loadMoreData() async {
        guard !isLoading, hasMoreData else { return }

        let requestGeneration = accountStore.accountGeneration
        let requestUserId = accountStore.currentUserId
        let requestIsLoggedIn = accountStore.isLoggedIn
        let requestContentType = contentType
        let requestCacheKey = cacheKey
        let requestNextUrl = nextUrl

        isLoading = true
        error = nil

        do {
            let result: (illusts: [Illusts], nextUrl: String?)
            if let next = requestNextUrl {
                if requestIsLoggedIn {
                    result = try await PixivAPI.shared.illustAPI.getIllustsByURL(next)
                } else {
                    result = try await WalkthroughAPI().getWalkthroughIllustsByURL(next)
                }
            } else if requestContentType == .manga {
                if requestIsLoggedIn {
                    result = try await PixivAPI.shared.mangaAPI.getRecommendedManga()
                } else {
                    result = try await PixivAPI.shared.mangaAPI.getRecommendedMangaNoLogin()
                }
            } else if requestIsLoggedIn {
                result = try await PixivAPI.shared.illustAPI.getRecommendedIllusts()
            } else {
                result = try await WalkthroughAPI().getWalkthroughIllusts()
            }

            guard isCurrentRequest(
                generation: requestGeneration,
                userId: requestUserId,
                isLoggedIn: requestIsLoggedIn,
                contentType: requestContentType
            ) else { return }

            appendIllusts(result.illusts)
            nextUrl = result.nextUrl
            hasMoreData = result.nextUrl != nil
            isLoading = false

            if nextUrl == nil {
                cache.set((illusts, result.nextUrl), forKey: requestCacheKey, expiration: expiration)
            }
        } catch {
            guard isCurrentRequest(
                generation: requestGeneration,
                userId: requestUserId,
                isLoggedIn: requestIsLoggedIn,
                contentType: requestContentType
            ) else { return }

            self.error = error.localizedDescription
            isLoading = false
        }
    }

    func resetIllusts() {
        knownIDs.removeAll()
        illusts = []
        filteredIllusts = []
        blurredIDs = []
        nextUrl = nil
        hasMoreData = true
        isLoading = true
    }

    func resetForAccountChange() {
        requestGeneration = accountStore.accountGeneration
        resetIllusts()
        error = nil
        recommendedUsersStore.users = []
        recommendedUsersStore.nextUrl = nil
        recommendedUsersStore.error = nil
        recommendedUsersStore.isLoading = true
        searchStore.clearMemoryCache()
    }

    private func filteredProjection(from source: [Illusts]) -> [Illusts] {
        let base = settingStore.filterIllusts(source)
        switch contentType {
        case .all, .manga:
            return base
        case .illust:
            return base.filter { $0.type != "manga" }
        }
    }

    private func blurredIllustIDs(in items: [Illusts]) -> Set<Int> {
        let settings = settingStore.userSetting
        var ids = Set<Int>()
        for item in items where settings.shouldBlurIllust(item) {
            ids.insert(item.id)
        }
        return ids
    }

    private func replaceIllusts(with items: [Illusts]) {
        knownIDs.removeAll(keepingCapacity: true)
        knownIDs.reserveCapacity(items.count)
        illusts = items.filter { knownIDs.insert($0.id).inserted }
        recalculateFilteredIllusts()
    }

    private func appendIllusts(_ items: [Illusts]) {
        let additions = items.filter { knownIDs.insert($0.id).inserted }
        guard !additions.isEmpty else { return }
        illusts.append(contentsOf: additions)
        let visible = filteredProjection(from: additions)
        guard !visible.isEmpty else { return }
        filteredIllusts.append(contentsOf: visible)
        let blurred = blurredIllustIDs(in: visible)
        if !blurred.isEmpty { blurredIDs.formUnion(blurred) }
    }

    private func isCurrentRequest(
        generation: UInt,
        userId: String,
        isLoggedIn: Bool,
        contentType: TypeFilterButton.ContentType
    ) -> Bool {
        requestGeneration == generation &&
            accountStore.accountGeneration == generation &&
            accountStore.currentUserId == userId &&
            accountStore.isLoggedIn == isLoggedIn &&
            self.contentType == contentType
    }
}
