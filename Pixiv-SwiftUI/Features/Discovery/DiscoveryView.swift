import SwiftUI

struct DiscoveryView: View {
    @Environment(AccountStore.self) private var account
    @Environment(UserSettingStore.self) private var settings
    @State private var mode = DiscoveryMode.all
    @State private var store = DiscoveryStore()

    var body: some View {
        let scope = DiscoveryStore.Scope(mode: mode, account: account)
        Group {
            if scope.canLoad {
                DiscoveryFeed(store: store, scope: scope)
                    .id(scope)
            } else {
                ContentUnavailableView {
                    Label("需要 Web 登录", systemImage: "person.crop.circle.badge.exclamationmark")
                } description: {
                    Text("请在账号菜单中登录 Pixiv 网页版，然后重试。")
                } actions: {
                    if !account.isLoggedIn {
                        Button("登录") {
                            NotificationCenter.default.post(name: .showLoginSheet, object: nil)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .navigationTitle("发现")
        .toolbar {
            ToolbarItem {
                Menu {
                    Picker("年龄筛选", selection: $mode) {
                        Text("全部").tag(DiscoveryMode.all)
                        Text("全年龄").tag(DiscoveryMode.safe)
                        Text("R-18").tag(DiscoveryMode.r18)
                    }
                } label: {
                    Label("年龄筛选", systemImage: "line.3.horizontal.decrease")
                }
                .menuIndicator(.hidden)
                .disabled(!scope.canLoad)
            }
            #if os(macOS)
            ToolbarItem {
                RefreshButton {
                    await store.refresh(scope, account: account, settings: settings)
                }
                .disabled(!scope.canLoad || store.pager.isLoading)
            }
            #endif
        }
        .task(id: scope) {
            await store.activate(scope, account: account, settings: settings)
        }
        .onFilterSettingsChange(from: settings) {
            store.recalculateFilters(settings)
        }
    }
}

private struct DiscoveryFeed: View {
    let store: DiscoveryStore
    let scope: DiscoveryStore.Scope
    @Environment(AccountStore.self) private var account
    @Environment(UserSettingStore.self) private var settings

    var body: some View {
        FeedScrollView(refresh: {
            await store.refresh(scope, account: account, settings: settings)
        }) { metrics in
            if store.scope != scope || (!store.pager.hasLoaded && store.pager.error == nil) {
                SkeletonIllustWaterfallGrid(
                    columnCount: metrics.columnCount, itemCount: metrics.columnCount * 3,
                    width: metrics.contentWidth, spacing: metrics.spacing
                )
                .padding(.horizontal, metrics.horizontalInset)
            } else {
                if !store.visibleArtworks.isEmpty {
                    DiscoveryGrid(artworks: store.visibleArtworks, metrics: metrics, revision: store.revision) { item, source in
                        .discoveryArtwork(DiscoveryDetailRequest(
                            id: item.id, title: item.title, store: store, scope: scope, returnSource: source
                        ))
                    }
                } else if store.pager.error == nil {
                    ContentUnavailableView("暂无发现作品", systemImage: "photo.on.rectangle.angled")
                }
                FeedFooter(pager: store.pager, count: store.visibleArtworks.count) { manual in
                    await store.loadMore(scope, manual: manual, account: account, settings: settings)
                }
            }
        }
    }
}

#if DEBUG
#Preview {
    PixivNavigationStack {
        DiscoveryView()
    }
    .environment(AccountStore.shared)
    .environment(UserSettingStore.shared)
    .environment(BookmarkActionService.shared)
    .environment(ThemeManager(userSettingStore: .shared))
    .withGlobalToast()
}

#Preview("Discovery Grid") {
    let artwork = DiscoveryArtwork(
        id: 1, title: "Discovery Artwork", userID: "1", userName: "Artist", imageURL: "",
        width: 800, height: 1200, tags: [], xRestrict: 0, aiType: 0, isMasked: false, illustType: 1,
        pageCount: 4, bookmarkIsPrivate: false
    )
    PixivNavigationStack {
        FeedScrollView(refresh: {}) { metrics in
            DiscoveryGrid(artworks: [artwork], metrics: metrics, revision: 0) { item, _ in
                .illustLoader(id: item.id)
            }
        }
    }
    .environment(UserSettingStore.shared)
    .environment(BookmarkActionService.shared)
    .environment(ThemeManager(userSettingStore: .shared))
    .withGlobalToast()
}
#endif
