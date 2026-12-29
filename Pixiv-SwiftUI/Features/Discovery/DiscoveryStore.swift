import Foundation
import Observation

@MainActor
@Observable
final class DiscoveryStore {
    struct Scope: Hashable {
        let mode: DiscoveryMode
        let accountGeneration: UInt
        let webSessionGeneration: UInt
        let userID: String
        let canLoad: Bool

        @MainActor
        init(mode: DiscoveryMode, account: AccountStore) {
            self.mode = mode
            accountGeneration = account.accountGeneration
            webSessionGeneration = account.webSessionGeneration
            userID = account.currentUserId
            canLoad = account.isWebLoggedIn
        }
    }

    let pager = FeedPagination<UInt>()
    private(set) var scope: Scope?
    private(set) var visibleArtworks: [DiscoveryArtwork] = []
    private(set) var visibleArtworkIDs: [Int] = []
    private(set) var revision: UInt = 0
    @ObservationIgnored private var append: (token: UInt, task: Task<Void, Never>)?
    @ObservationIgnored private var artworks: [DiscoveryArtwork] = []
    @ObservationIgnored private var seen: Set<Int> = []

    func activate(_ scope: Scope, account: AccountStore, settings: UserSettingStore) async {
        guard !Task.isCancelled, scope == Scope(mode: scope.mode, account: account) else { return }
        if self.scope != scope {
            append?.task.cancel()
            append = nil
            self.scope = scope
            pager.reset()
            clearArtworks()
        }
        guard !pager.hasLoaded, pager.error == nil, scope.canLoad else { return }
        await loadFirstPage(scope, account: account, settings: settings)
    }

    func refresh(_ scope: Scope, account: AccountStore, settings: UserSettingStore) async {
        guard canRequest(scope, account: account), !pager.isLoading else { return }
        await loadFirstPage(scope, account: account, settings: settings)
    }

    func loadMore(
        _ scope: Scope, manual: Bool, account: AccountStore, settings: UserSettingStore
    ) async {
        guard canRequest(scope, account: account) else { return }
        if let append {
            await append.task.value
            return
        }
        if manual && pager.failedRefresh {
            await refresh(scope, account: account, settings: settings)
            return
        }
        guard let batch = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        let task = Task {
            await load(scope, account: account, settings: settings, token: token, batch: batch)
            if append?.token == token { append = nil }
        }
        append = (token, task)
        await task.value
    }

    func fetchDetail(id: Int, scope: Scope, account: AccountStore) async throws -> Illusts {
        guard canRequest(scope, account: account) else { throw CancellationError() }
        let artwork = try await PixivAPI.shared.illustAPI.getIllustDetail(illustId: id)
        guard canRequest(scope, account: account) else { throw CancellationError() }
        return artwork
    }

    func canLoadMoreDetails(scope: Scope, account: AccountStore) -> Bool {
        canRequest(scope, account: account) && pager.next != nil && !pager.failedRefresh
    }

    func loadMoreForDetails(_ scope: Scope, account: AccountStore, settings: UserSettingStore) async throws {
        let oldCount = visibleArtworkIDs.count
        var manual = pager.isPaused || pager.error != nil
        while canLoadMoreDetails(scope: scope, account: account), let cursor = pager.next {
            await loadMore(scope, manual: manual, account: account, settings: settings)
            guard canRequest(scope, account: account) else { throw CancellationError() }
            if let error = pager.error { throw error }
            if visibleArtworkIDs.count != oldCount || pager.next == cursor || pager.isPaused { return }
            manual = false
        }
    }

    func recalculateFilters(_ settings: UserSettingStore) {
        visibleArtworks = settings.filterDiscoveryArtworks(artworks)
        visibleArtworkIDs = visibleArtworks.map(\.id)
        revision &+= 1
    }

    private func canRequest(_ scope: Scope, account: AccountStore) -> Bool {
        !Task.isCancelled && scope.canLoad && self.scope == scope && scope == Scope(mode: scope.mode, account: account)
    }

    private func loadFirstPage(_ scope: Scope, account: AccountStore, settings: UserSettingStore) async {
        let token = pager.beginRefresh()
        await load(scope, account: account, settings: settings, token: token, batch: nil)
    }

    private func load(
        _ scope: Scope, account: AccountStore, settings: UserSettingStore, token: UInt, batch: UInt?
    ) async {
        do {
            let items = try await PixivAPI.shared.getDiscoveryArtworks(mode: scope.mode, userID: scope.userID)
            guard pager.isCurrent(token) else { return }
            guard canRequest(scope, account: account) else {
                pager.cancel()
                return
            }
            if batch == nil { clearArtworks() }
            let start = artworks.count
            for item in items where seen.insert(item.id).inserted {
                artworks.append(item)
            }
            let added = settings.filterDiscoveryArtworks(artworks[start...])
            visibleArtworks.append(contentsOf: added)
            visibleArtworkIDs.append(contentsOf: added.lazy.map(\.id))
            pager.succeed(token, next: (batch ?? 0) &+ 1, added: added.count)
        } catch {
            guard pager.isCurrent(token) else { return }
            guard canRequest(scope, account: account) else {
                pager.cancel()
                return
            }
            if let error = error as? DiscoveryAPIError, case .webLoginRequired = error {
                account.markWebSessionExpired(generation: scope.webSessionGeneration)
                pager.reset()
                clearArtworks()
            } else {
                pager.fail(token, error: error)
            }
        }
    }

    private func clearArtworks() {
        artworks.removeAll()
        visibleArtworks.removeAll()
        visibleArtworkIDs.removeAll()
        seen.removeAll()
        revision &+= 1
    }
}

extension DiscoveryArtwork {
    var isSpoiler: Bool { !spoilerTags.isDisjoint(with: tags) }
}
