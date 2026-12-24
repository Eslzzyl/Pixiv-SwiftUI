import Foundation
import os.log

/// 标签翻译服务单例
@MainActor
final class TagTranslationService {
    static let shared = TagTranslationService()

    /// [tagName: [languageCode: translation]]
    private var translations: [String: [String: String]] = [:]
    private var canonicalNames: [String: String] = [:]
    private var observedCanonicalNames = Set<String>()
    private(set) var timestamp: String = ""
    private(set) var isLoaded: Bool = false

    /// 当前系统语言代码（如 "zh"、"en"、"ja"）
    private var currentLanguageCode: String {
        Locale.current.language.languageCode?.identifier ?? "en"
    }

    /// 元标签正则表达式：匹配 "前缀+数字+users入り" 格式
    private let usersInRegex = try? NSRegularExpression(pattern: "^(.*?)(\\d+)users入り$", options: [])
    /// 元标签正则表达式：匹配 "前缀+生誕祭" 或 "前缀+誕生祭"
    private let birthdayRegex = try? NSRegularExpression(pattern: "^(.*?)(?:生誕|誕生)祭$", options: [])
    /// 元标签正则表达式：匹配 "前缀+生誕祭/誕生祭+数字"
    private let birthdayNumberRegex = try? NSRegularExpression(pattern: "^(.*?)(?:生誕|誕生)祭(\\d+)$", options: [])

    private init() {
        loadTranslations()
    }

    /// 从 Bundle 加载翻译数据
    private func loadTranslations() {
        guard let url = Bundle.main.url(forResource: "tags", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            AppLog.tagTranslation.error("Failed to load tags.json from Bundle")
            return
        }

        do {
            let tagTranslations = try JSONDecoder().decode(TagTranslations.self, from: data)
            self.translations = tagTranslations.tags
            for name in translations.keys.sorted() {
                canonicalNames[TagCustomizationStore.normalized(name)] = name
            }
            self.timestamp = tagTranslations.timestamp
            self.isLoaded = true
            AppLog.tagTranslation.info("Successfully loaded \(self.translations.count) tag translations")
        } catch {
            AppLog.tagTranslation.error("Failed to decode tags.json: \(error.localizedDescription)")
        }
    }

    /// 获取当前系统语言对应的翻译
    /// - Parameter tagName: 标签名称
    /// - Returns: 翻译文本，如果该语言无译文则返回 nil
    func preferredTranslation(for tagName: String) -> String? {
        TagCustomizationStore.shared.record(for: tagName)?
            .customTranslations[TagCustomizationStore.currentLanguageID] ?? bundledTranslation(for: tagName)
    }

    func bundledTranslation(for tagName: String) -> String? {
        translations[tagName]?[currentLanguageCode]
    }

    func rememberCanonicalTag(_ name: String) {
        observedCanonicalNames.insert(name)
        let normalized = TagCustomizationStore.normalized(name)
        if canonicalNames[normalized] == nil { canonicalNames[normalized] = name }
    }

    func canonicalTag(matching text: String) -> String? {
        if translations[text] != nil || observedCanonicalNames.contains(text)
            || TagCustomizationStore.shared.record(for: text) != nil { return text }
        let normalized = TagCustomizationStore.normalized(text)
        return canonicalNames[normalized] ?? TagCustomizationStore.shared.records.first {
            TagCustomizationStore.normalized($0.tagName) == normalized
        }?.tagName
    }

    /// 处理元标签（如 xxx100users入り、xxx生誕祭）
    /// - Parameter tagName: 标签名称
    /// - Returns: 优化后的翻译，如果不是元标签格式则返回 nil
    private func getMetaTagTranslation(for tagName: String) -> String? {
        // 元标签后缀为中文，仅当系统语言为中文时启用
        guard currentLanguageCode == "zh" else { return nil }

        let range = NSRange(tagName.startIndex..., in: tagName)

        // 1. 匹配 xxx生誕祭[数字] / xxx誕生祭[数字]
        if let regex = birthdayNumberRegex,
           let match = regex.firstMatch(in: tagName, options: [], range: range),
           let prefixRange = Range(match.range(at: 1), in: tagName),
           let numberRange = Range(match.range(at: 2), in: tagName) {
            let prefix = String(tagName[prefixRange])
            let number = String(tagName[numberRange])
            if !prefix.isEmpty {
                let prefixTranslation = preferredTranslation(for: prefix) ?? prefix
                return "\(prefixTranslation)\(number)生日"
            }
        }

        // 2. 匹配 xxx生誕祭 / xxx誕生祭
        if let regex = birthdayRegex,
           let match = regex.firstMatch(in: tagName, options: [], range: range),
           let prefixRange = Range(match.range(at: 1), in: tagName) {
            let prefix = String(tagName[prefixRange])
            if !prefix.isEmpty {
                let prefixTranslation = preferredTranslation(for: prefix) ?? prefix
                return "\(prefixTranslation)生日"
            }
        }

        // 3. 匹配 xxx[数字]users入り
        if let regex = usersInRegex,
           let match = regex.firstMatch(in: tagName, options: [], range: range),
           let prefixRange = Range(match.range(at: 1), in: tagName),
           let numberRange = Range(match.range(at: 2), in: tagName) {
            let prefix = String(tagName[prefixRange])
            let number = String(tagName[numberRange])
            let prefixTranslation = prefix.isEmpty ? "" : (preferredTranslation(for: prefix) ?? prefix)
            return "\(prefixTranslation)\(number)用户收藏"
        }

        return nil
    }

    /// 获取显示的翻译
    /// - Parameters:
    ///   - tagName: 标签名称
    ///   - officialTranslation: API 官方翻译
    /// - Returns: 根据显示模式返回对应翻译
    func getDisplayTranslation(for tagName: String, officialTranslation: String?) -> String? {
        let displayMode = UserSettingStore.shared.userSetting.tagTranslationDisplayMode
        switch displayMode {
        case 0:
            return nil
        case 1:
            return officialTranslation
        case 2:
            if let customTranslation = TagCustomizationStore.shared.record(for: tagName)?
                .customTranslations[TagCustomizationStore.currentLanguageID] {
                return customTranslation
            }
            if let metaTranslation = getMetaTagTranslation(for: tagName) {
                return metaTranslation
            }
            return preferredTranslation(for: tagName) ?? officialTranslation
        default:
            return officialTranslation
        }
    }

    /// 检查当前系统语言下是否有该标签的翻译
    func hasTranslation(for tagName: String) -> Bool {
        preferredTranslation(for: tagName) != nil
    }

    /// 搜索标签（支持 tag 名和当前语言翻译双向搜索）
    /// - Parameters:
    ///   - query: 搜索关键词
    ///   - limit: 最大返回数量
    /// - Returns: 统一搜索建议数组
    func searchTags(query: String, limit: Int = 20) -> [UnifiedSearchSuggestion] {
        let normalizedQuery = TagCustomizationStore.normalized(query)
        guard !normalizedQuery.isEmpty, limit > 0 else { return [] }
        var matches: [String: UnifiedSearchSuggestion] = [:]

        func consider(_ value: String, tagName: String, personal: Bool, translation: Bool = false) {
            let normalized = TagCustomizationStore.normalized(value)
            let type: TagMatchType
            if normalized == normalizedQuery {
                type = personal ? .exactPersonal : (translation ? .exactTranslation : .exactName)
            } else if normalized.hasPrefix(normalizedQuery) {
                type = personal ? .prefixPersonal : (translation ? .prefixTranslation : .prefixName)
            } else if normalized.contains(normalizedQuery) {
                type = personal ? .containsPersonal : (translation ? .containsTranslation : .containsName)
            } else {
                return
            }
            if let existing = matches[tagName], let previous = existing.matchType,
               previous.priority <= type.priority { return }
            matches[tagName] = UnifiedSearchSuggestion(
                tagName: tagName,
                displayTranslation: getDisplayTranslation(for: tagName, officialTranslation: nil),
                source: .localTranslation(matchType: type),
                matchedAlias: personal ? value : nil
            )
        }

        for (tagName, languages) in translations {
            consider(tagName, tagName: tagName, personal: false)
            if let translation = languages[currentLanguageCode] {
                consider(translation, tagName: tagName, personal: false, translation: true)
            }
        }
        for record in TagCustomizationStore.shared.records {
            if translations[record.tagName] == nil {
                consider(record.tagName, tagName: record.tagName, personal: false)
            }
            if let translation = record.customTranslations[TagCustomizationStore.currentLanguageID] {
                consider(translation, tagName: record.tagName, personal: true)
            }
            for alias in record.aliases {
                consider(alias, tagName: record.tagName, personal: true)
            }
        }

        return Array(matches.values.sorted(by: UnifiedSearchSuggestion.precedes).prefix(limit))
    }
}
