import Foundation

struct TagQueryResolver {
    struct Token: Equatable, Sendable {
        let index: Int
        let text: String
        let value: String
        let isExcluded: Bool
        let isOperator: Bool
    }

    struct AmbiguousTerm: Identifiable, Equatable, Sendable {
        let tokenIndex: Int
        let text: String
        let candidates: [String]

        var id: Int { tokenIndex }
    }

    struct Resolution: Identifiable, Equatable, Sendable {
        let normalizedQuery: String
        let tokens: [Token]
        let resolvedValues: [String]
        let resolvedQuery: String
        let ambiguities: [AmbiguousTerm]

        var id: String { normalizedQuery }
        var isComplete: Bool { ambiguities.isEmpty }
    }

    private let canonicalLookup: (String) -> String?
    private let aliasLookup: (String) -> [String]

    init(
        canonicalLookup: @escaping (String) -> String?,
        aliasLookup: @escaping (String) -> [String]
    ) {
        self.canonicalLookup = canonicalLookup
        self.aliasLookup = aliasLookup
    }

    static func normalizeWhitespace(_ text: String) -> String {
        text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    func tokenize(_ query: String) -> [Token] {
        let normalized = Self.normalizeWhitespace(query)
        return normalized.split(separator: " ").enumerated().map { index, substring in
            let text = String(substring)
            let isExcluded = text.first == "-" && text.count > 1
            let value = isExcluded ? String(text.dropFirst()) : text
            let isOperator = value.caseInsensitiveCompare("OR") == .orderedSame && !isExcluded
            return Token(index: index, text: text, value: value, isExcluded: isExcluded, isOperator: isOperator)
        }
    }

    func resolve(_ query: String) -> Resolution {
        let normalized = Self.normalizeWhitespace(query)
        let preliminaryTokens = tokenize(normalized)
        let hasStandaloneOR = preliminaryTokens.contains(where: \.isOperator)

        if !normalized.isEmpty, !hasStandaloneOR {
            if let canonical = canonicalLookup(normalized), !canonical.isEmpty {
                let token = Token(index: 0, text: normalized, value: normalized, isExcluded: false, isOperator: false)
                return Resolution(
                    normalizedQuery: normalized,
                    tokens: [token],
                    resolvedValues: [canonical],
                    resolvedQuery: canonical,
                    ambiguities: []
                )
            }
            let wholeQueryCandidates = uniqueCandidates(aliasLookup(normalized))
            if wholeQueryCandidates.count == 1 {
                let token = Token(index: 0, text: normalized, value: normalized, isExcluded: false, isOperator: false)
                return Resolution(
                    normalizedQuery: normalized,
                    tokens: [token],
                    resolvedValues: [wholeQueryCandidates[0]],
                    resolvedQuery: wholeQueryCandidates[0],
                    ambiguities: []
                )
            }
            if wholeQueryCandidates.count > 1 {
                let token = Token(index: 0, text: normalized, value: normalized, isExcluded: false, isOperator: false)
                return Resolution(
                    normalizedQuery: normalized,
                    tokens: [token],
                    resolvedValues: [normalized],
                    resolvedQuery: normalized,
                    ambiguities: [AmbiguousTerm(tokenIndex: 0, text: normalized, candidates: wholeQueryCandidates)]
                )
            }
        }

        let tokens = preliminaryTokens
        var resolvedValues = tokens.map(\.value)
        var output = tokens.map(\.text)
        var ambiguities: [AmbiguousTerm] = []

        for token in tokens where !token.isOperator {
            if let canonical = canonicalLookup(token.value), !canonical.isEmpty {
                resolvedValues[token.index] = canonical
                output[token.index] = token.isExcluded ? "-\(canonical)" : canonical
                continue
            }

            let candidates = uniqueCandidates(aliasLookup(token.value))
            if candidates.count == 1 {
                resolvedValues[token.index] = candidates[0]
                output[token.index] = token.isExcluded ? "-\(candidates[0])" : candidates[0]
            } else if candidates.count > 1 {
                ambiguities.append(AmbiguousTerm(tokenIndex: token.index, text: token.text, candidates: candidates))
            }
        }

        return Resolution(
            normalizedQuery: normalized,
            tokens: tokens,
            resolvedValues: resolvedValues,
            resolvedQuery: output.joined(separator: " "),
            ambiguities: ambiguities
        )
    }

    func resolve(_ resolution: Resolution, choices: [Int: String]) -> String {
        var output = resolution.tokens.map(\.text)
        for token in resolution.tokens where !token.isOperator {
            var value = resolution.resolvedValues[token.index]
            if let ambiguity = resolution.ambiguities.first(where: { $0.tokenIndex == token.index }),
               let choice = choices[token.index], ambiguity.candidates.contains(choice) {
                value = choice
            }
            output[token.index] = token.isExcluded ? "-\(value)" : value
        }
        return output.joined(separator: " ")
    }

    func completedSearchText(currentInput: String, suggestion: String) -> String {
        Self.completedSearchText(currentInput: currentInput, suggestion: suggestion)
    }

    static func completedSearchText(currentInput: String, suggestion: String) -> String {
        let hasTrailingWhitespace = currentInput.unicodeScalars.last.map {
            CharacterSet.whitespacesAndNewlines.contains($0)
        } ?? false
        var tokens = currentInput
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        let exclusion = !hasTrailingWhitespace && tokens.last?.first == "-" ? "-" : ""
        let completed = "\(exclusion)\(suggestion)"
        if hasTrailingWhitespace || tokens.isEmpty {
            tokens.append(completed)
        } else {
            tokens[tokens.count - 1] = completed
        }
        return tokens.joined(separator: " ") + " "
    }

    private func uniqueCandidates(_ candidates: [String]) -> [String] {
        var seen = Set<String>()
        return candidates.filter { candidate in
            guard !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            return seen.insert(candidate).inserted
        }
    }
}
