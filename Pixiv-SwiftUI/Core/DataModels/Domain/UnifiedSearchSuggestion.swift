import Foundation

enum TagMatchType: Int, Codable {
    case exactName = 0
    case prefixName = 1
    case exactTranslation = 2
    case prefixTranslation = 3
    case containsName = 4
    case containsTranslation = 5
    case exactPersonal = 6
    case prefixPersonal = 7
    case containsPersonal = 8

    var priority: Int {
        switch self {
        case .exactName: return 0
        case .exactPersonal: return 1
        case .exactTranslation: return 2
        case .prefixName: return 3
        case .prefixPersonal: return 4
        case .prefixTranslation: return 5
        case .containsName: return 7
        case .containsPersonal: return 8
        case .containsTranslation: return 9
        }
    }
}

enum SuggestionSource: Codable {
    case localTranslation(matchType: TagMatchType)
    case officialAPI
}

struct UnifiedSearchSuggestion: Identifiable, Hashable {
    let id: String
    let tagName: String
    let displayTranslation: String?
    let source: SuggestionSource
    let matchedAlias: String?
    let officialTranslation: String?

    init(
        tagName: String,
        displayTranslation: String?,
        source: SuggestionSource,
        matchedAlias: String? = nil,
        officialTranslation: String? = nil
    ) {
        self.id = tagName
        self.tagName = tagName
        self.displayTranslation = displayTranslation
        self.source = source
        self.matchedAlias = matchedAlias
        self.officialTranslation = officialTranslation
    }

    var matchType: TagMatchType? {
        switch source {
        case .localTranslation(let type):
            return type
        case .officialAPI:
            return nil
        }
    }

    var isLocalMatch: Bool {
        if case .localTranslation = source {
            return true
        }
        return false
    }

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        let leftPriority = lhs.matchType?.priority ?? 6
        let rightPriority = rhs.matchType?.priority ?? 6
        if leftPriority != rightPriority { return leftPriority < rightPriority }
        if lhs.tagName.count != rhs.tagName.count { return lhs.tagName.count < rhs.tagName.count }
        return lhs.tagName < rhs.tagName
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(tagName)
    }

    static func == (lhs: UnifiedSearchSuggestion, rhs: UnifiedSearchSuggestion) -> Bool {
        return lhs.tagName == rhs.tagName
    }
}
