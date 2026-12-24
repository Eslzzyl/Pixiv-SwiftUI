import Foundation

struct FavoriteTagsSessionProjection: Equatable {
    private(set) var ids: [Int] = []

    mutating func reset(
        updates: [FavoriteTagUpdate],
        selection: FavoriteTagsTagSelection,
        readFilter: FavoriteTagsReadFilter,
        visibleIDs: Set<Int>
    ) {
        ids = Self.matchingIDs(
            updates: updates,
            selection: selection,
            readFilter: readFilter,
            visibleIDs: visibleIDs
        )
    }

    mutating func merge(
        updates: [FavoriteTagUpdate],
        selection: FavoriteTagsTagSelection,
        readFilter: FavoriteTagsReadFilter,
        visibleIDs: Set<Int>
    ) {
        let sourceIDs = Set(
            updates.lazy
                .filter { selection.matches($0) && visibleIDs.contains($0.illust.id) }
                .map { $0.illust.id }
        )
        ids.removeAll { !sourceIDs.contains($0) }

        let additions = Self.matchingIDs(
            updates: updates,
            selection: selection,
            readFilter: readFilter,
            visibleIDs: visibleIDs
        )
        let knownIDs = Set(ids)
        ids.append(contentsOf: additions.lazy.filter { !knownIDs.contains($0) })
    }

    private static func matchingIDs(
        updates: [FavoriteTagUpdate],
        selection: FavoriteTagsTagSelection,
        readFilter: FavoriteTagsReadFilter,
        visibleIDs: Set<Int>
    ) -> [Int] {
        var seen = Set<Int>()
        return updates.compactMap { update in
            guard selection.matches(update), visibleIDs.contains(update.illust.id) else { return nil }
            if readFilter == .unread, update.isRead || update.isHistorical { return nil }
            guard seen.insert(update.illust.id).inserted else { return nil }
            return update.illust.id
        }
    }
}

struct FavoriteTagsSession: Equatable {
    private(set) var accountGeneration: UInt?
    var projection = FavoriteTagsSessionProjection()

    mutating func begin(
        generation: UInt,
        updates: [FavoriteTagUpdate],
        selection: FavoriteTagsTagSelection,
        readFilter: FavoriteTagsReadFilter,
        visibleIDs: Set<Int>
    ) -> Bool {
        guard accountGeneration != generation else { return false }
        accountGeneration = generation
        projection.reset(
            updates: updates,
            selection: selection,
            readFilter: readFilter,
            visibleIDs: visibleIDs
        )
        return true
    }

    mutating func invalidate() {
        accountGeneration = nil
        projection = FavoriteTagsSessionProjection()
    }
}

enum FavoriteTagsTagSelection: Hashable {
    case all
    case tag(String)

    func matches(_ update: FavoriteTagUpdate) -> Bool {
        switch self {
        case .all:
            return true
        case .tag(let name):
            return update.tagNames.contains(name)
        }
    }
}

enum FavoriteTagsReadFilter: String, CaseIterable, Identifiable {
    case unread
    case all

    var id: String { rawValue }
}
