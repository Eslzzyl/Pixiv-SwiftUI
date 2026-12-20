import Foundation
import Observation

@MainActor
@Observable
final class SpotlightStore {
    static let shared = SpotlightStore()

    private let api = SpotlightAPI()
    private let cache: CacheStorageProtocol = CacheManager.shared
    private let userDefaults = UserDefaults.standard
    private let expiration: CacheExpiration = .hours(23)

    var source: SpotlightListSource = .category(.illustration)
    var articles: [SpotlightArticle] = []
    var currentPage: Int = 1
    var hasNextPage: Bool = false
    var isLoading: Bool = false
    var isLoadingMore: Bool = false
    var error: AppError?

    var searchHistory: [String] = []
    private let maxHistoryCount = 10
    private let historyKey = "spotlight_search_history"

    let pager = FeedPagination<Int>()

    private var cacheKey: String {
        switch source {
        case .category(let category):
            return "spotlight_\(category.rawValue)"
        case .search(let query):
            return "spotlight_search_\(query)"
        }
    }

    init() {
        loadSearchHistory()
    }

    func switchSource(_ newSource: SpotlightListSource) async {
        guard source != newSource else { return }
        pager.reset()
        source = newSource
        articles = []
        currentPage = 1
        hasNextPage = false
        error = nil
        await fetch()
    }

    func fetch(forceRefresh: Bool = false) async {
        let token = pager.beginRefresh()
        let requestSource = source
        let account = AccountStore.shared.accountGeneration
        let requestCacheKey = cacheKey
        isLoading = true
        isLoadingMore = false
        error = nil
        if !forceRefresh, let cached: ([SpotlightArticle], Int, Bool) = cache.get(forKey: requestCacheKey) {
            (articles, currentPage, hasNextPage) = cached
            isLoading = false
            pager.succeed(token, next: hasNextPage ? currentPage + 1 : nil, added: articles.count)
            return
        }
        do {
            let result = try await fetchFromSource(requestSource, page: 1)
            guard pager.isCurrent(token), source == requestSource, account == AccountStore.shared.accountGeneration else { return }
            articles = result.articles.uniqueFeedItems()
            currentPage = result.currentPage
            hasNextPage = result.hasNextPage
            cache.set((articles, currentPage, hasNextPage), forKey: requestCacheKey, expiration: expiration)
            isLoading = false
            pager.succeed(token, next: result.hasNextPage ? result.currentPage + 1 : nil, added: articles.count)
        } catch {
            guard pager.isCurrent(token), source == requestSource, account == AccountStore.shared.accountGeneration else { return }
            isLoading = false
            self.error = AppError.networkError(error.localizedDescription)
            pager.fail(token, error: error)
        }
    }

    func loadMore(manual: Bool = false) async {
        guard let page = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        let requestSource = source
        let account = AccountStore.shared.accountGeneration
        isLoadingMore = true
        error = nil
        do {
            let result = try await fetchFromSource(requestSource, page: page)
            guard pager.isCurrent(token), source == requestSource, account == AccountStore.shared.accountGeneration else { return }
            var seen = Set(articles.map(\.id))
            let newArticles = result.articles.filter { seen.insert($0.id).inserted }
            articles.append(contentsOf: newArticles)
            currentPage = result.currentPage
            hasNextPage = result.hasNextPage
            isLoadingMore = false
            pager.succeed(token, next: result.hasNextPage ? result.currentPage + 1 : nil, added: newArticles.count)
        } catch {
            guard pager.isCurrent(token), source == requestSource, account == AccountStore.shared.accountGeneration else { return }
            isLoadingMore = false
            self.error = AppError.networkError(error.localizedDescription)
            pager.fail(token, error: error)
        }
    }

    private func fetchFromSource(_ source: SpotlightListSource, page: Int) async throws -> SpotlightAPI.ArticleListResult {
        switch source {
        case .category(let category):
            return try await api.getCategoryArticles(category: category, page: page)
        case .search(let query):
            return try await api.searchArticles(query: query, page: page)
        }
    }

    func search(_ query: String) async {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            await switchSource(.category(.illustration))
            return
        }

        addToHistory(trimmedQuery)
        await switchSource(.search(query: trimmedQuery))
    }

    func clearSearch() async {
        await switchSource(.category(.illustration))
    }

    func addToHistory(_ query: String) {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return }

        searchHistory.removeAll { $0 == trimmedQuery }
        searchHistory.insert(trimmedQuery, at: 0)

        if searchHistory.count > maxHistoryCount {
            searchHistory = Array(searchHistory.prefix(maxHistoryCount))
        }

        saveSearchHistory()
    }

    func removeFromHistory(_ query: String) {
        searchHistory.removeAll { $0 == query }
        saveSearchHistory()
    }

    func clearHistory() {
        searchHistory = []
        saveSearchHistory()
    }

    private func loadSearchHistory() {
        if let saved = userDefaults.stringArray(forKey: historyKey) {
            searchHistory = saved
        }
    }

    private func saveSearchHistory() {
        userDefaults.set(searchHistory, forKey: historyKey)
    }

    func clear() {
        pager.reset()
        isLoading = false
        isLoadingMore = false
        articles = []
        currentPage = 1
        hasNextPage = false
        error = nil
    }
}

@MainActor
@Observable
final class SpotlightDetailStore {
    private let api = SpotlightAPI()

    var detail: SpotlightArticleDetail?
    var isLoading: Bool = false
    var error: AppError?

    func fetch(url: String, languageCode: Int = 0) async {
        isLoading = true
        error = nil

        do {
            detail = try await api.fetchArticleDetail(url: url, languageCode: languageCode)
        } catch {
            self.error = AppError.networkError(error.localizedDescription)
        }

        isLoading = false
    }

    func clear() {
        detail = nil
        error = nil
    }
}
