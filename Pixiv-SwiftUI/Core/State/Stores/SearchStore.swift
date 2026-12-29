import SwiftUI
import Observation
import os.log

@MainActor
@Observable
class SearchStore {
    static let shared = SearchStore()

    var searchText: String = "" {
        didSet {
            guard oldValue != searchText else { return }
            scheduleSuggestions(debounced: true)
        }
    }
    var searchHistory: [SearchTag] = []
    var suggestions: [UnifiedSearchSuggestion] = []
    var trendTags: [TrendTag] = []
    var isLoadingTrendTags: Bool = false
    var recommendedSearchTags: [TrendTag] = []
    var isLoadingRecommendedTags: Bool = false
    var recommendedTagsLoadFailed = false
    var recommendByTagGroups: [RecommendByTagGroup] = []

    private var suggestionTask: Task<Void, Never>?
    private var suggestionsActive = false
    private let api = PixivAPI.shared
    private let cache: CacheStorageProtocol
    private let authSession: AuthSessionProtocol
    private let suggestionManager = SearchSuggestionManager.shared

    private let trendTagsExpiration: CacheExpiration = .hours(1)
    private let recommendedTagsExpiration: CacheExpiration = .hours(1)
    private var requestGeneration: UInt = 0
    private var tagRequest: UInt = 0
    private var suggestionRequest: UInt = 0

    private var historyKey: String {
        let userId = authSession.currentUserId
        return "SearchHistoryTags_\(userId)"
    }

    init(
        authSession: AuthSessionProtocol = AccountStore.shared,
        cache: CacheStorageProtocol = CacheManager.shared
    ) {
        self.authSession = authSession
        self.cache = cache
        loadSearchHistory()

        NotificationCenter.default.addObserver(
            forName: .tagCustomizationsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshSuggestions()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .accountDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clearMemoryCache()
                self?.loadSearchHistory()
            }
        }
    }

    func loadSearchHistory() {
        if let data = UserDefaults.standard.data(forKey: historyKey),
           let history = try? JSONDecoder().decode([SearchTag].self, from: data) {
            self.searchHistory = history
        } else {
            self.searchHistory = []
        }
    }

    func saveSearchHistory() {
        if let data = try? JSONEncoder().encode(searchHistory) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }

    func addHistory(_ tag: SearchTag) {
        var tagToInsert = tag

        if let index = searchHistory.firstIndex(where: { $0.name == tag.name }) {
            let existingTag = searchHistory[index]
            // 如果新 tag 没有翻译名，但旧 tag 有，则使用旧 tag 的翻译名
            if tagToInsert.translatedName == nil && existingTag.translatedName != nil {
                tagToInsert = existingTag
            }
            searchHistory.remove(at: index)
        }

        searchHistory.insert(tagToInsert, at: 0)
        if searchHistory.count > 100 {
            searchHistory.removeLast()
        }
        saveSearchHistory()
    }

    func addHistory(_ text: String) {
        addHistory(SearchTag(name: text, translatedName: nil))
    }

    func clearHistory() {
        searchHistory = []
        saveSearchHistory()
    }

    func removeHistory(_ name: String) {
        searchHistory.removeAll { $0.name == name }
        saveSearchHistory()
    }

    var suggestedID: Int? {
        guard let match = searchText.firstMatch(of: /\b\d+\b/) else { return nil }
        return Int(match.output)
    }

    private func activeSuggestionToken(in text: String) -> String? {
        guard !text.isEmpty else { return nil }
        guard let lastScalar = text.unicodeScalars.last, !CharacterSet.whitespacesAndNewlines.contains(lastScalar) else {
            return nil
        }

        let tokens = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }

        guard var token = tokens.last else { return nil }
        if token.hasPrefix("-"), token.count > 1 {
            token.removeFirst()
        }
        guard !token.isEmpty, token.uppercased() != "OR" else {
            return nil
        }
        return token
    }

    func fetchTrendTags() async {
        let cacheKey = CacheManager.trendTagsKey()
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId

        if let cached: [TrendTag] = cache.get(forKey: cacheKey) {
            AppLog.search.debug("Use cached trend tags for key: \(cacheKey)")
            self.trendTags = cached
            return
        }

        guard authSession.isLoggedIn else {
            AppLog.search.debug("Skip fetching trend tags in guest mode")
            return
        }

        isLoadingTrendTags = true
        defer {
            if isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) {
                isLoadingTrendTags = false
            }
        }

        do {
            let tags = try await api.searchAPI.getIllustTrendTags()
            guard isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            self.trendTags = tags
            cache.set(tags, forKey: cacheKey, expiration: trendTagsExpiration)
        } catch {
            AppLog.search.error("Failed to fetch trend tags: \(error.localizedDescription, privacy: .public)")
        }
    }

    func fetchRecommendedTags(forceRefresh: Bool = false) async {
        // 推荐标签 / 为你推荐标签依赖 Pixiv Web Ajax 会话（cookies）。
        // 没有有效的 Web 登录时不要请求，也不要用热门标签兜底，避免“推荐=热门”的错乱。
        guard authSession.isWebLoggedIn else {
            AppLog.search.debug("Skip fetching recommended tags: Web(Ajax) not logged in")
            return
        }

        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestWebSessionGeneration = authSession.webSessionGeneration
        let requestUserId = authSession.currentUserId
        let tagsKey = CacheManager.recommendedTagsKey(userId: requestUserId) + "_raw_translations_v2"
        let groupsKey = CacheManager.recommendByTagGroupsKey(userId: requestUserId) + "_raw_translations_v2"

        if !forceRefresh,
           let cachedTags: [TrendTag] = cache.get(forKey: tagsKey),
           let cachedGroups: [RecommendByTagGroup] = cache.get(forKey: groupsKey) {
            AppLog.search.debug("Use cached recommended tags and groups")
            self.recommendedSearchTags = cachedTags
            self.recommendByTagGroups = cachedGroups
        }

        guard forceRefresh || !isLoadingRecommendedTags else { return }
        recommendedTagsLoadFailed = false
        tagRequest &+= 1
        let token = tagRequest
        isLoadingRecommendedTags = true
        defer {
            if token == tagRequest && isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) {
                isLoadingRecommendedTags = false
            }
        }

        do {
            let response = try await api.getSearchSuggestion(mode: "all")
            guard token == tagRequest, authSession.webSessionGeneration == requestWebSessionGeneration,
                  isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            guard !response.error else { throw NetworkError.invalidResponse }

            // 只展示“推荐标签”。热门标签由 App API 的趋势标签模块单独展示。
            let displayTags: [SuggestionTag] = response.body.recommendTags?.illust ?? []

            if displayTags.isEmpty && (response.body.recommendByTags?.illust.isEmpty ?? true) { return }

            // 构建索引用于快速寻找缩略图
            var thumbnailMap: [String: SuggestionThumbnail] = [:]
            if let thumbnails = response.body.thumbnails {
                for thumb in thumbnails {
                    thumbnailMap[thumb.id] = thumb
                }
            }

            // 翻译字典
            let translations = response.body.tagTranslation ?? [:]

            // 构建分组标签对象用于首页的展示 (recommendByTags)
            var newRecommendByTagGroups: [RecommendByTagGroup] = []
            if let tagGroups = response.body.recommendByTags?.illust {
                newRecommendByTagGroups = tagGroups.compactMap { tag -> RecommendByTagGroup? in
                    let illusts: [TrendTagIllust] = tag.ids.compactMap { idItem in
                        let idString: String
                        switch idItem {
                        case .string(let str): idString = str
                        case .int(let i): idString = String(i)
                        }

                        guard let thumb = thumbnailMap[idString] else { return nil }
                        return TrendTagIllust(
                            id: Int(thumb.id) ?? 0,
                            title: thumb.title,
                            imageUrls: ImageUrlsDTO(
                                squareMedium: thumb.url,
                                medium: thumb.url,
                                large: thumb.url
                            ),
                            width: nil,
                            height: nil
                        )
                    }
                    guard !illusts.isEmpty else { return nil }
                    let officialTrans = translations[tag.tag]?.zh ?? translations[tag.tag]?.en
                    return RecommendByTagGroup(tag: tag.tag, translatedName: officialTrans, illusts: illusts)
                }
            }
            self.recommendByTagGroups = newRecommendByTagGroups

            self.recommendedSearchTags = displayTags.compactMap { tag -> TrendTag? in
                // 找到第一个 ID 对应的插画
                guard let firstId = tag.ids.first else { return nil }
                let idString: String
                switch firstId {
                case .string(let str): idString = str
                case .int(let i): idString = String(i)
                }

                guard let thumb = thumbnailMap[idString] else { return nil }

                let officialTrans = translations[tag.tag]?.zh ?? translations[tag.tag]?.en
                let trendIllust = TrendTagIllust(
                    id: Int(thumb.id) ?? 0,
                    title: thumb.title,
                    imageUrls: ImageUrlsDTO(
                        squareMedium: thumb.url,
                        medium: thumb.url,
                        large: thumb.url
                    ),
                    width: nil,
                    height: nil
                )

                return TrendTag(
                    tag: tag.tag,
                    translatedName: officialTrans,
                    illust: trendIllust
                )
            }

            // 缓存结果
            cache.set(self.recommendedSearchTags, forKey: tagsKey, expiration: recommendedTagsExpiration)
            cache.set(self.recommendByTagGroups, forKey: groupsKey, expiration: recommendedTagsExpiration)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), token == tagRequest,
                  authSession.webSessionGeneration == requestWebSessionGeneration,
                  isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            recordRecommendedTagsFailure(error, webSessionGeneration: requestWebSessionGeneration)
        }
    }

    private func recordRecommendedTagsFailure(_ error: Error, webSessionGeneration: UInt) {
        if case NetworkError.httpError(401) = error {
            authSession.markWebSessionExpired(generation: webSessionGeneration)
        } else {
            recommendedTagsLoadFailed = true
        }
        AppLog.search.error("Failed to fetch recommended tags via Ajax: \(error.localizedDescription, privacy: .public)")
        AppLog.search.debug("Ajax state: isLoggedIn=\(self.authSession.isLoggedIn), isWebLoggedIn=\(self.authSession.isWebLoggedIn), hasAjaxSession=\(self.authSession.hasAjaxSession)")
    }

    func setSuggestionsActive(_ active: Bool) {
        guard suggestionsActive != active else { return }
        suggestionsActive = active
        if active {
            scheduleSuggestions(debounced: true)
        } else {
            cancelSuggestions()
        }
    }

    func cancelSuggestions() {
        suggestionRequest &+= 1
        suggestionTask?.cancel()
        suggestionTask = nil
        if !suggestions.isEmpty { suggestions = [] }
    }

    func refreshSuggestions() {
        scheduleSuggestions(debounced: false)
    }

    private func scheduleSuggestions(debounced: Bool) {
        cancelSuggestions()
        guard suggestionsActive, let word = activeSuggestionToken(in: searchText) else { return }
        let request = suggestionRequest
        suggestionTask = Task { [weak self] in
            if debounced {
                do {
                    try await Task.sleep(for: .milliseconds(300))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            await self.fetchSuggestions(word: word, request: request)
        }
    }

    private func fetchSuggestions(word: String, request: UInt) async {
        let generation = requestGeneration
        let revision = TagCustomizationStore.shared.revision
        suggestions = TagTranslationService.shared.searchTags(query: word, limit: 30)
        let matches = await suggestionManager.fetchSuggestions(query: word)
        guard !Task.isCancelled, suggestionsActive, request == suggestionRequest,
              generation == requestGeneration, revision == TagCustomizationStore.shared.revision,
              word == activeSuggestionToken(in: searchText) else { return }
        suggestions = matches
    }

    func clearMemoryCache() {
        requestGeneration &+= 1
        cancelSuggestions()
        self.trendTags = []
        self.recommendedSearchTags = []
        self.recommendByTagGroups = []
        self.suggestions = []
        self.isLoadingTrendTags = false
        self.isLoadingRecommendedTags = false
        self.recommendedTagsLoadFailed = false
        AppLog.search.debug("Memory cache cleared")
    }

    private func isCurrentRequest(
        generation: UInt,
        accountGeneration: UInt,
        userId: String
    ) -> Bool {
        self.requestGeneration == generation &&
            authSession.accountGeneration == accountGeneration &&
            authSession.currentUserId == userId
    }
}
