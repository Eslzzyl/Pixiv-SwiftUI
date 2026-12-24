import Foundation
import SwiftData

@Model
final class TagCustomization {
    @Attribute(.unique) var tagName: String
    var customTranslations: [String: String]
    var aliases: [String]
    var updatedAt: Date

    init(record: TagCustomizationRecord) {
        tagName = record.tagName
        customTranslations = record.customTranslations
        aliases = record.aliases
        updatedAt = record.updatedAt
    }

    var record: TagCustomizationRecord {
        TagCustomizationRecord(
            tagName: tagName,
            customTranslations: customTranslations,
            aliases: aliases,
            updatedAt: updatedAt
        )
    }
}
