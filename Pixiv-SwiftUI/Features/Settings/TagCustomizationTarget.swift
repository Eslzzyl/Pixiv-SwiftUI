import Foundation

struct TagCustomizationTarget: Identifiable {
    let tagName: String
    let officialTranslation: String?

    var id: String { tagName }

    init(tagName: String, officialTranslation: String? = nil) {
        self.tagName = tagName
        self.officialTranslation = officialTranslation
    }
}
