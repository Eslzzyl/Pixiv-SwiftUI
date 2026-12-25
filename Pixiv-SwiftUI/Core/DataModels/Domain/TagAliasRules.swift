import Foundation

enum TagAliasRules {
    static func isValid(_ value: String) -> Bool {
        let alias = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !alias.contains(where: \.isWhitespace)
            && alias.uppercased() != "OR"
            && !alias.hasPrefix("-")
    }
}
