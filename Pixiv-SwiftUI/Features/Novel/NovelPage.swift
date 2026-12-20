import SwiftUI

struct NovelPage: View {
    private var store = NovelStore.shared
    @State private var navigationRouter = PixivNavigationRouter()
    @State private var showProfilePanel = false
    var accountStore: AccountStore = AccountStore.shared
    @Environment(\.scenePhase) private var scenePhase

    private var isLoggedIn: Bool {
        accountStore.isLoggedIn
    }

    var body: some View {
        @Bindable var navigationRouter = navigationRouter

        return NavigationStack(path: $navigationRouter.path) {
            Group {
                if !isLoggedIn {
                    NovelNotLoggedInView(onLogin: {
                        NotificationCenter.default.post(name: .showLoginSheet, object: nil)
                    })
                } else {
                    ScrollView {
                        LazyVStack(spacing: 16) {
                            NovelHorizontalList(
                                title: String(localized: "推荐"),
                                novels: store.recomNovels,
                                listType: .recommend,
                                isLoading: store.isLoadingRecom
                            )

                            NovelHorizontalList(
                                title: String(localized: "关注新作"),
                                novels: store.followingNovels,
                                listType: .following,
                                isLoading: store.isLoadingFollowing
                            )

                            NovelHorizontalList(
                                title: String(localized: "收藏"),
                                novels: store.bookmarkNovels,
                                listType: .bookmarks(userId: accountStore.currentAccount?.userId ?? ""),
                                isLoading: store.isLoadingBookmark
                            )

                            NovelRankingPreview(store: store)
                        }
                        .padding(.vertical, 8)
                    }
                    .feedRefreshable { await store.loadAll(forceRefresh: true) }
                    .navigationTitle("小说")
                    .pixivNavigationDestinations(using: navigationRouter)
                    .task(id: accountStore.accountGeneration) {
                        await store.loadAll()
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .refreshCurrentPage)) { _ in
                        Task { await store.loadAll(forceRefresh: true) }
                    }
                }
            }
            .onChange(of: accountStore.accountGeneration) { navigationRouter.popToRoot() }
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .primaryAction) {
                    ProfileButton(accountStore: accountStore, isPresented: $showProfilePanel)
                }
                .hideSharedBackgroundIfAvailable()
                #endif
                #if os(macOS)
                if isLoggedIn {
                    ToolbarItem {
                        RefreshButton(refreshAction: { await store.loadAll(forceRefresh: true) })
                    }
                }
                #endif
            }
            .sheet(isPresented: $showProfilePanel.preservingSheetPresentation(while: scenePhase)) {
                #if os(iOS)
                ProfilePanelView(
                    accountStore: accountStore,
                    isPresented: $showProfilePanel,
                    parentNavigationRouter: navigationRouter
                )
                #endif
            }
            .environment(\.pixivNavigationRouter, navigationRouter)
        }
    }
}

struct NovelNotLoggedInView: View {
    let onLogin: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "book.closed")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)

            VStack(spacing: 8) {
                Text("登录后解锁更多小说")
                    .font(.title2)
                    .fontWeight(.semibold)

                Text("关注作者、收藏小说，同步阅读进度")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button(action: onLogin) {
                Text("立即登录")
                    .frame(maxWidth: 200)
            }
            .buttonStyle(.borderedProminent)

            Spacer()
        }
        .padding()
    }
}

#Preview {
    NovelPage()
}
