import Foundation

struct TagCustomizationRecord: Codable, Equatable, Identifiable, Sendable {
    var tagName: String
    var customTranslations: [String: String]
    var aliases: [String]
    var updatedAt: Date

    var id: String { tagName }
}
