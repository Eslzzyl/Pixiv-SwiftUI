import Foundation

struct TagCustomizationTarget: Identifiable, Hashable {
    let tagName: String
    let officialTranslation: String?

    var id: String { tagName }

    init(tagName: String, officialTranslation: String? = nil) {
        self.tagName = tagName
        self.officialTranslation = officialTranslation
    }
}
