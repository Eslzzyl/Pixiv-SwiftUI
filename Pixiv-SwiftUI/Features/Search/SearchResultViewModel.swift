import Foundation
import os.log

struct SearchFilterState: Equatable {
    var bookmarkFilter: BookmarkFilterOption = .none
    var searchTarget: SearchTargetOption = .partialMatchForTags
    var showsAIGeneratedWorks = true
    var startDate: Date?
    var endDate: Date?

    var hasDateRange: Bool {
        startDate != nil || endDate != nil
    }

    var hasActiveFilters: Bool {
        bookmarkFilter != .none
            || searchTarget != .partialMatchForTags
            || !showsAIGeneratedWorks
            || hasDateRange
    }
}

@MainActor
@Observable
final class SearchResultViewModel {
    let word: String
    let originalWord: String?
    let preloadToken: UUID?

    var sortOption: SearchSortOption
    var novelSortOption: SearchSortOption
    var filterState = SearchFilterState()
    private(set) var filteredIllusts: [Illusts] = []
    private(set) var filteredUsers: [UserPreviews] = []
    private(set) var filteredNovels: [Novel] = []
    private var cachedShouldBlurFlags: [Int: Bool] = [:]
    let illustPager = FeedPagination<String>()
    let novelPager = FeedPagination<String>()
    @ObservationIgnored let store: SearchResultStore
    @ObservationIgnored private let settingStore: UserSettingStore
    @ObservationIgnored private let accountStore: AccountStore

    init(
        word: String,
        originalWord: String? = nil,
        preloadToken: UUID?,
        store: SearchResultStore = SearchResultStore(),
        settingStore: UserSettingStore = .shared,
        accountStore: AccountStore = .shared
    ) {
        self.word = word
        self.originalWord = originalWord
        self.preloadToken = preloadToken
        self.store = store
        self.settingStore = settingStore
        self.accountStore = accountStore
        let defaultSort = SearchSortOption(rawValue: settingStore.userSetting.defaultSearchSort) ?? .dateDesc
        self.sortOption = defaultSort
        self.novelSortOption = defaultSort
    }

    var usersQuery: String {
        originalWord ?? word
    }

    private var contentQuery: String {
        filterState.searchTarget == .titleAndCaption ? (originalWord ?? word) : word
    }

    // MARK: - Filtered Results

    func recalculateFilteredResults() {
        filteredIllusts = settingStore.filterIllusts(store.illustResults)
        filteredUsers = settingStore.filterUserPreviews(store.userResults)
        filteredNovels = settingStore.filterNovels(store.novelResults)
        cachedShouldBlurFlags = filteredIllusts.reduce(into: [:]) { flags, illust in
            flags[illust.id] = settingStore.userSetting.shouldBlurIllust(illust)
        }
    }

    var shouldShowIllustBookmarkCount: Bool {
        sortOption == .popularDesc && settingStore.userSetting.showSearchPopularBookmarkCount
    }

    var shouldShowNovelBookmarkCount: Bool {
        novelSortOption != .popularDesc || settingStore.userSetting.showSearchPopularBookmarkCount
    }

    // MARK: - Blur Cache

    func shouldBlurFromCache(for illust: Illusts) -> Bool {
        cachedShouldBlurFlags[illust.id] ?? false
    }

    // MARK: - Search Orchestration

    func performIllustSearch() async {
        let token = illustPager.beginRefresh()
        defer { if illustPager.isCurrent(token) && illustPager.isLoading { illustPager.fail(token, error: CancellationError()) } }
        let accountGeneration = accountStore.accountGeneration
        await store.search(
            word: contentQuery,
            sort: sortOption.rawValue,
            preferLocalPopularSort: sortOption == .popularDesc && accountStore.currentAccount?.isPremium != 1,
            allowsPseudoPopularPreload: accountStore.currentAccount?.isPremium != 1,
            preloadToken: preloadToken,
            showsAIGenerated: filterState.showsAIGeneratedWorks,
            bookmarkFilter: filterState.bookmarkFilter,
            searchTarget: filterState.searchTarget,
            startDate: filterState.startDate,
            endDate: filterState.endDate,
            isCurrent: { self.illustPager.isCurrent(token) && self.accountStore.accountGeneration == accountGeneration }
        )
        guard illustPager.isCurrent(token), accountStore.accountGeneration == accountGeneration else { return }
        if Task.isCancelled { illustPager.fail(token, error: CancellationError()); return }
        if let error = store.error { illustPager.fail(token, error: error); return }
        recalculateFilteredResults()
        illustPager.succeed(token, next: store.illustPaginationCursor, added: filteredIllusts.count)
    }

    func performNovelSearch(force: Bool = false) async {
        let token = novelPager.beginRefresh()
        defer { if novelPager.isCurrent(token) && novelPager.isLoading { novelPager.fail(token, error: CancellationError()) } }
        let accountGeneration = accountStore.accountGeneration
        await store.searchNovels(
            word: contentQuery,
            force: force,
            sort: novelSortOption.rawValue,
            preferLocalPopularSort: novelSortOption == .popularDesc && accountStore.currentAccount?.isPremium != 1,
            allowsPseudoPopularPreload: accountStore.currentAccount?.isPremium != 1,
            showsAIGenerated: filterState.showsAIGeneratedWorks,
            bookmarkFilter: filterState.bookmarkFilter,
            searchTarget: filterState.searchTarget,
            startDate: filterState.startDate,
            endDate: filterState.endDate,
            isCurrent: { self.novelPager.isCurrent(token) && self.accountStore.accountGeneration == accountGeneration }
        )
        guard novelPager.isCurrent(token), accountStore.accountGeneration == accountGeneration else { return }
        if Task.isCancelled { novelPager.fail(token, error: CancellationError()); return }
        if let error = store.error { novelPager.fail(token, error: error); return }
        recalculateFilteredResults()
        novelPager.succeed(token, next: store.novelPaginationCursor, added: filteredNovels.count)
    }

    func cancelRequests() {
        illustPager.cancel()
        novelPager.cancel()
        store.cancelBackgroundTasks()
    }

    func resetResults(accountChanged: Bool) {
        illustPager.reset()
        novelPager.reset()
        store.resetResults(accountChanged: accountChanged)
        recalculateFilteredResults()
    }

    func performCurrentTabSearch(selectedTab: Int, force: Bool = false) async {
        switch selectedTab {
        case 0:
            if force || !illustPager.hasLoaded { await performIllustSearch() }
        case 1:
            if force || !novelPager.hasLoaded { await performNovelSearch(force: force) }
        default:
            if force || !store.userPager.hasLoaded { await store.refreshUsers(word: usersQuery) }
        }
    }

    // MARK: - Load More

    func loadMoreIllustResults(manual: Bool = false) async {
        guard let token = illustPager.beginAppend(manual: manual) else { return }
        defer { if illustPager.isCurrent(token) && illustPager.isLoading { illustPager.fail(token, error: CancellationError()) } }
        let accountGeneration = accountStore.accountGeneration
        let oldCount = filteredIllusts.count
        await store.loadMoreIllusts(
            word: contentQuery,
            sort: sortOption.rawValue,
            preferLocalPopularSort: sortOption == .popularDesc && accountStore.currentAccount?.isPremium != 1,
            showsAIGenerated: filterState.showsAIGeneratedWorks,
            bookmarkFilter: filterState.bookmarkFilter,
            searchTarget: filterState.searchTarget,
            startDate: filterState.startDate,
            endDate: filterState.endDate,
            isCurrent: { self.illustPager.isCurrent(token) && self.accountStore.accountGeneration == accountGeneration }
        )
        guard illustPager.isCurrent(token), accountStore.accountGeneration == accountGeneration else { return }
        if Task.isCancelled { illustPager.fail(token, error: CancellationError()); return }
        if let error = store.illustLoadMoreError { illustPager.fail(token, error: error); return }
        recalculateFilteredResults()
        illustPager.succeed(token, next: store.illustPaginationCursor, added: max(0, filteredIllusts.count - oldCount))
    }

    func loadMoreNovelResults(manual: Bool = false) async {
        guard let token = novelPager.beginAppend(manual: manual) else { return }
        defer { if novelPager.isCurrent(token) && novelPager.isLoading { novelPager.fail(token, error: CancellationError()) } }
        let accountGeneration = accountStore.accountGeneration
        let oldCount = filteredNovels.count
        await store.loadMoreNovels(
            word: contentQuery,
            sort: novelSortOption.rawValue,
            preferLocalPopularSort: novelSortOption == .popularDesc && accountStore.currentAccount?.isPremium != 1,
            showsAIGenerated: filterState.showsAIGeneratedWorks,
            bookmarkFilter: filterState.bookmarkFilter,
            searchTarget: filterState.searchTarget,
            startDate: filterState.startDate,
            endDate: filterState.endDate,
            isCurrent: { self.novelPager.isCurrent(token) && self.accountStore.accountGeneration == accountGeneration }
        )
        guard novelPager.isCurrent(token), accountStore.accountGeneration == accountGeneration else { return }
        if Task.isCancelled { novelPager.fail(token, error: CancellationError()); return }
        if let error = store.novelLoadMoreError { novelPager.fail(token, error: error); return }
        recalculateFilteredResults()
        novelPager.succeed(token, next: store.novelPaginationCursor, added: max(0, filteredNovels.count - oldCount))
    }
}
