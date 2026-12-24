import Foundation
import SwiftData

@Model
final class FavoriteTagPersist {
    @Attribute(.unique) var tagName: String
    var createdAt: Date

    init(record: FavoriteTagRecord) {
        tagName = record.tagName
        createdAt = record.createdAt
    }

    var record: FavoriteTagRecord {
        FavoriteTagRecord(tagName: tagName, createdAt: createdAt)
    }
}

@Model
final class FavoriteTagCheckPersist {
    @Attribute(.unique) var cacheKey: String
    var accountID: String
    var tagName: String
    var lastCheckedAt: Date?
    var baselineAt: Date?
    var completedThrough: Date?
    var lastAttemptAt: Date?
    var hasMore: Bool
    var errorMessage: String?
    var isInitialized: Bool
    var nextURL: String?
    var coverageStartDate: Date?
    var coverageEndDate: Date?

    init(accountID: String, tagName: String) {
        self.cacheKey = Self.key(accountID: accountID, tagName: tagName)
        self.accountID = accountID
        self.tagName = tagName
        self.lastCheckedAt = nil
        self.baselineAt = nil
        self.completedThrough = nil
        self.lastAttemptAt = nil
        self.hasMore = false
        self.errorMessage = nil
        self.isInitialized = false
        self.nextURL = nil
        self.coverageStartDate = nil
        self.coverageEndDate = nil
    }

    static func key(accountID: String, tagName: String) -> String {
        "\(accountID)\u{1F}\(tagName)"
    }
}

@Model
final class FavoriteTagIllustPersist {
    @Attribute(.unique) var cacheKey: String
    var accountID: String
    var illustID: Int
    var illustData: Data
    var tagNames: [String]
    var isRead: Bool
    var isHistorical: Bool
    var isTombstone: Bool
    var displayOrder: Int
    var firstSeenAt: Date
    var updatedAt: Date

    init(
        accountID: String,
        illustID: Int,
        illustData: Data,
        tagNames: [String],
        isRead: Bool,
        isHistorical: Bool,
        displayOrder: Int,
        firstSeenAt: Date,
        updatedAt: Date
    ) {
        self.cacheKey = Self.key(accountID: accountID, illustID: illustID)
        self.accountID = accountID
        self.illustID = illustID
        self.illustData = illustData
        self.tagNames = tagNames
        self.isRead = isRead
        self.isHistorical = isHistorical
        self.isTombstone = false
        self.displayOrder = displayOrder
        self.firstSeenAt = firstSeenAt
        self.updatedAt = updatedAt
    }

    static func key(accountID: String, illustID: Int) -> String {
        "\(accountID)\u{1F}\(illustID)"
    }
}
