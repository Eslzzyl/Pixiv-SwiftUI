import Foundation
import os.log

@MainActor
final class SearchSuggestionManager {
    static let shared = SearchSuggestionManager()

    private let tagTranslationService = TagTranslationService.shared
    private let api = PixivAPI.shared

    private init() {}

    /// 获取搜索建议（合并本地翻译和官方 API）
    /// - Parameters:
    ///   - query: 搜索关键词
    ///   - limit: 最大返回数量
    /// - Returns: 合并后的搜索建议
    func fetchSuggestions(query: String, limit: Int = 30) async -> [UnifiedSearchSuggestion] {
        guard !query.isEmpty else { return [] }

        let revision = TagCustomizationStore.shared.revision
        let localResults = tagTranslationService.searchTags(query: query, limit: limit)

        var officialResults: [UnifiedSearchSuggestion] = []
        do {
            let apiSuggestions = try await api.searchAPI.getSearchAutoCompleteKeywords(word: query)
            for tag in apiSuggestions {
                tagTranslationService.rememberCanonicalTag(tag.name)
                let displayTranslation = tagTranslationService.getDisplayTranslation(
                    for: tag.name,
                    officialTranslation: tag.translatedName
                )
                let suggestion = UnifiedSearchSuggestion(
                    tagName: tag.name,
                    displayTranslation: displayTranslation,
                    source: .officialAPI,
                    officialTranslation: tag.translatedName
                )
                officialResults.append(suggestion)
            }
        } catch {
            AppLog.search.error("Failed to fetch API suggestions: \(error.localizedDescription, privacy: .public)")
        }

        let currentLocal = revision == TagCustomizationStore.shared.revision
            ? localResults : tagTranslationService.searchTags(query: query, limit: limit)
        let mergedResults = mergeResults(local: currentLocal, official: officialResults, limit: limit)

        return mergedResults
    }

    /// 合并本地和官方结果
    private func mergeResults(
        local: [UnifiedSearchSuggestion],
        official: [UnifiedSearchSuggestion],
        limit: Int
    ) -> [UnifiedSearchSuggestion] {
        let officialByName = Dictionary(official.map { ($0.tagName, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var merged: [UnifiedSearchSuggestion] = []
        for suggestion in local where seen.insert(suggestion.tagName).inserted {
            merged.append(UnifiedSearchSuggestion(
                tagName: suggestion.tagName,
                displayTranslation: suggestion.displayTranslation ?? officialByName[suggestion.tagName]?.displayTranslation,
                source: suggestion.source,
                matchedAlias: suggestion.matchedAlias,
                officialTranslation: officialByName[suggestion.tagName]?.officialTranslation
            ))
        }
        for suggestion in official where seen.insert(suggestion.tagName).inserted {
            merged.append(suggestion)
        }
        merged.sort(by: UnifiedSearchSuggestion.precedes)
        return Array(merged.prefix(max(0, limit)))
    }
}
