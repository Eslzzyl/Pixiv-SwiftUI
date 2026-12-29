import Foundation

struct IllustDetailOnDemandSource {
    let artworkIDs: @MainActor () -> [Int]
    let fetchArtwork: @MainActor (Int) async throws -> Illusts
    let hasMore: IllustDetailNavigationLoadingState
    let loadMore: @MainActor () async throws -> Void
}

struct IllustDetailNavigationItems: Equatable {
    struct Entry {
        let id: Int
        let artwork: Illusts?
    }

    private enum Storage: Equatable {
        case artworks([Illusts])
        case ids([Int])
    }

    private let storage: Storage

    init(artworks: [Illusts]) { storage = .artworks(artworks) }
    init(ids: [Int]) { storage = .ids(ids) }

    var indices: Range<Int> { 0..<count }
    var count: Int {
        switch storage {
        case .artworks(let items): items.count
        case .ids(let ids): ids.count
        }
    }

    subscript(index: Int) -> Entry {
        switch storage {
        case .artworks(let items): Entry(id: items[index].id, artwork: items[index])
        case .ids(let ids): Entry(id: ids[index], artwork: nil)
        }
    }
}

struct IllustDetailNavigationContext {
    let items: IllustDetailNavigationItems
    let selectedIndex: Int

    init(_ source: [Illusts], selected: Illusts) {
        let selectedID = selected.id
        var seen = Set<Int>(minimumCapacity: source.count)
        var index: Int?
        var artworks: [Illusts] = []
        artworks.reserveCapacity(source.count + 1)
        for artwork in source where seen.insert(artwork.id).inserted {
            if artwork.id == selectedID { index = artworks.count }
            artworks.append(artwork)
        }
        if index == nil { artworks.insert(selected, at: 0) }
        items = IllustDetailNavigationItems(artworks: artworks)
        selectedIndex = index ?? 0
    }

    init(ids: [Int], selectedID: Int) {
        if let index = ids.firstIndex(of: selectedID) {
            items = IllustDetailNavigationItems(ids: ids)
            selectedIndex = index
        } else {
            items = IllustDetailNavigationItems(ids: [selectedID] + ids)
            selectedIndex = 0
        }
    }
}
