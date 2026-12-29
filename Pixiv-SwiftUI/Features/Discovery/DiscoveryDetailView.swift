import SwiftUI

struct DiscoveryDetailRequest: Hashable {
    let id: Int
    let title: String
    let store: DiscoveryStore
    let scope: DiscoveryStore.Scope
    let returnSource: IllustDetailTransitionSource?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.store === rhs.store && lhs.scope == rhs.scope && lhs.returnSource == rhs.returnSource
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(ObjectIdentifier(store))
        hasher.combine(scope)
        hasher.combine(returnSource)
    }
}

struct DiscoveryDetailView: View {
    let request: DiscoveryDetailRequest

    @Environment(AccountStore.self) private var account
    @Environment(UserSettingStore.self) private var settings
    @State private var target: IllustDetailNavigationTarget?
    @State private var errorMessage: String?
    @State private var attempt = 0

    var body: some View {
        if DiscoveryStore.Scope(mode: request.scope.mode, account: account) != request.scope {
            ContentUnavailableView("作品不可用", systemImage: "photo.badge.exclamationmark")
        } else if let target {
            IllustDetailBrowserView(target: target, transitionSource: request.returnSource)
        } else {
            loadStatus
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(Text(verbatim: request.title))
                .toolbarTitleDisplayMode(.inline)
                .task(id: attempt) { await loadDetail() }
        }
    }

    @ViewBuilder
    private var loadStatus: some View {
        if let errorMessage {
            ContentUnavailableView {
                Label("加载失败", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: errorMessage)
            } actions: {
                Button("重试") {
                    self.errorMessage = nil
                    attempt &+= 1
                }
                .buttonStyle(.bordered)
            }
        } else {
            ProgressView("加载中...")
        }
    }

    private func loadDetail() async {
        let store = request.store
        let scope = request.scope
        do {
            let artwork = try await store.fetchDetail(id: request.id, scope: scope, account: account)
            try Task.checkCancellation()
            target = IllustDetailNavigationTarget(
                illust: artwork,
                onDemand: IllustDetailOnDemandSource(
                    artworkIDs: { store.scope == scope ? store.visibleArtworkIDs : [] },
                    fetchArtwork: { try await store.fetchDetail(id: $0, scope: scope, account: account) },
                    hasMore: { store.canLoadMoreDetails(scope: scope, account: account) },
                    loadMore: { try await store.loadMoreForDetails(scope, account: account, settings: settings) }
                ),
                preview: nil
            )
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }
}
