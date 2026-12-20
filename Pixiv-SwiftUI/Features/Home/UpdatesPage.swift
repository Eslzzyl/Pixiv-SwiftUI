import SwiftUI
import Observation

@MainActor
@Observable
private final class UpdatesFeedProjection {
    var filteredUpdates: [Illusts] = []
    var shouldBlurMap: [Int: Bool] = [:]

    func recalculate(store: UpdatesStore, settingStore: UserSettingStore, contentType: TypeFilterButton.ContentType) {
        let base = settingStore.filterIllusts(store.updates)
        switch contentType {
        case .all:
            filteredUpdates = base
        case .illust:
            filteredUpdates = base.filter { $0.type != "manga" }
        case .manga:
            filteredUpdates = base.filter { $0.type == "manga" }
        }
        shouldBlurMap = filteredUpdates.reduce(into: [:]) { flags, item in
            flags[item.id] = settingStore.userSetting.shouldBlurIllust(item)
        }
    }

    func shouldBlur(for illust: Illusts) -> Bool {
        shouldBlurMap[illust.id] ?? false
    }
}

struct UpdatesPage: View {
    @State private var store = UpdatesStore()
    @State private var navigationRouter = PixivNavigationRouter()
    @State private var showProfilePanel = false
    @State private var contentType: TypeFilterButton.ContentType = .all
    @State private var selectedRestrict: TypeFilterButton.RestrictType? = .publicAccess
    @State private var feedProjection = UpdatesFeedProjection()
    @Environment(UserSettingStore.self) var settingStore
    @Environment(\.scenePhase) private var scenePhase
    var accountStore: AccountStore = AccountStore.shared

    private var restrictString: String {
        selectedRestrict == .privateAccess ? "private" : "public"
    }

    private var isLoggedIn: Bool {
        accountStore.isLoggedIn
    }

    private var skeletonItemCount: Int {
        #if os(macOS)
        32
        #else
        12
        #endif
    }

    var body: some View {
        @Bindable var navigationRouter = navigationRouter

        return NavigationStack(path: $navigationRouter.path) {
            Group {

                if !isLoggedIn {
                    NotLoggedInView {
                        NotificationCenter.default.post(name: .showLoginSheet, object: nil)
                    }
                } else {
                    UpdatesFeedContent(
                        store: store,
                        projection: feedProjection,
                        settingStore: settingStore,
                        accountStore: accountStore,
                        restrict: restrictString,
                        contentType: contentType,
                        skeletonItemCount: skeletonItemCount
                    )
                    .navigationTitle("动态")
                    .pixivNavigationDestinations(using: navigationRouter)
                }
            }
            .toolbar {
                ToolbarItem {
                    TypeFilterButton(
                        selectedType: $contentType,
                        restrict: .publicAccess,
                        selectedRestrict: $selectedRestrict,
                        cacheFilter: .constant(nil)
                    )
                    .menuIndicator(.hidden)
                }
                #if os(iOS)
                if #available(iOS 26.0, *) {
                    ToolbarSpacer(.fixed)
                }
                ToolbarItem {
                    ProfileButton(accountStore: accountStore, isPresented: $showProfilePanel)
                }
                .hideSharedBackgroundIfAvailable()
                #endif
                #if os(macOS)
                ToolbarItem {
                    RefreshButton(refreshAction: {
                        let userId = accountStore.currentAccount?.userId ?? ""
                        await store.refreshFollowing(userId: userId)
                        await store.refreshUpdates(restrict: restrictString)
                    })
                }
                #endif
            }
            .onChange(of: selectedRestrict) { _, newValue in
                if newValue != nil {
                    Task { await store.refreshUpdates(restrict: restrictString) }
                }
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
            .onChange(of: accountStore.navigationRequest, initial: true) { _, newValue in
                if let request = newValue {
                    switch request {
                    case .userDetail(let userId):
                        navigationRouter.push(.user(id: userId))
                    case .illustDetail(let illust):
                        navigationRouter.push(
                            IllustDetailNavigationSessionStore.shared.makeRoute(
                                illust: illust,
                                context: feedProjection.filteredUpdates,
                                contextProvider: { feedProjection.filteredUpdates },
                                hasMore: { store.nextUrlUpdates != nil },
                                loadMore: {
                                    await store.loadMoreUpdates()
                                    feedProjection.recalculate(store: store, settingStore: settingStore, contentType: contentType)
                                }
                            )
                        )
                    }
                    accountStore.navigationRequest = nil
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .refreshCurrentPage)) { _ in
                if isLoggedIn {
                    let userId = accountStore.currentAccount?.userId ?? ""
                    Task {
                        await store.refreshFollowing(userId: userId)
                        await store.refreshUpdates(restrict: restrictString)
                    }
                }
            }
            .onChange(of: accountStore.accountGeneration) { _, _ in
                navigationRouter.popToRoot()
                if isLoggedIn {
                    let userId = accountStore.currentAccount?.userId ?? ""
                    Task {
                        await store.refreshFollowing(userId: userId)
                        await store.refreshUpdates(restrict: restrictString)
                    }
                }
            }
            .task {
                guard isLoggedIn, !store.updatesPager.hasLoaded, !store.updatesPager.isLoading, store.error == nil else { return }
                let userId = accountStore.currentAccount?.userId ?? ""
                async let people: Void = store.fetchFollowing(userId: userId)
                async let works: Void = store.fetchUpdates(restrict: restrictString)
                _ = await (people, works)
            }
            .environment(\.pixivNavigationRouter, navigationRouter)
        }
    }
}

private struct UpdatesFeedContent: View {
    let store: UpdatesStore
    let projection: UpdatesFeedProjection
    let settingStore: UserSettingStore
    let accountStore: AccountStore
    let restrict: String
    let contentType: TypeFilterButton.ContentType
    let skeletonItemCount: Int

    private func refresh() async {
        async let people: Void = store.refreshFollowing(userId: accountStore.currentUserId)
        async let works: Void = store.refreshUpdates(restrict: restrict)
        _ = await (people, works)
    }

    var body: some View {
        FeedScrollView(refresh: refresh) { metrics in
                FollowingHorizontalList(store: store)
                    .padding(.vertical, 8)
                if let error = store.followingPager.error {
                    Button {
                        Task {
                            if store.followingPager.failedRefresh {
                                await store.refreshFollowing(userId: accountStore.currentUserId)
                            } else {
                                await store.loadMoreFollowing(manual: true)
                            }
                        }
                    } label: {
                        Text(error.localizedDescription + " · " + String(localized: "重试"))
                            .font(.caption)
                    }
                    .padding(.bottom, 8)
                }

                if (store.isLoadingUpdates || !store.hasFetchedUpdates) && store.updates.isEmpty {
                    SkeletonIllustWaterfallGrid(
                        columnCount: metrics.columnCount,
                        itemCount: skeletonItemCount,
                        width: metrics.contentWidth
                    )
                    .padding(.horizontal, metrics.horizontalInset)
                    .frame(minHeight: 400)
                    .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                } else if let error = store.error, store.updates.isEmpty, store.nextUrlUpdates == nil {
                    ErrorStateView(message: error.localizedDescription, retryAction: {
                        Task { await store.refreshUpdates(restrict: restrict) }
                    })
                    .frame(maxWidth: .infinity, minHeight: 200)
                } else {
                    if projection.filteredUpdates.isEmpty && store.nextUrlUpdates == nil {
                        UpdatesEmptyState()
                    }
                    IllustFeedGrid(items: projection.filteredUpdates, metrics: metrics, expiration: DefaultCacheExpiration.updates,
                                   contextProvider: { projection.filteredUpdates }, hasMore: { store.nextUrlUpdates != nil },
                                   loadMore: {
                                       await store.loadMoreUpdates()
                                       projection.recalculate(store: store, settingStore: settingStore, contentType: contentType)
                                   }, shouldBlur: projection.shouldBlur)
                    UpdatesPaginationFooter(store: store, projection: projection)
                }
        }
        .onChange(of: contentType) { _, _ in
            projection.recalculate(store: store, settingStore: settingStore, contentType: contentType)
        }
        .onChange(of: store.updatesRevision) { _, _ in
            projection.recalculate(store: store, settingStore: settingStore, contentType: contentType)
        }
        .onFilterSettingsChange(from: settingStore) {
            projection.recalculate(store: store, settingStore: settingStore, contentType: contentType)
        }
        .onAppear {
            projection.recalculate(store: store, settingStore: settingStore, contentType: contentType)
        }
    }
}

private struct UpdatesPaginationFooter: View {
    let store: UpdatesStore
    let projection: UpdatesFeedProjection

    var body: some View {
        FeedFooter(pager: store.updatesPager, count: projection.filteredUpdates.count) { manual in
            if store.updatesPager.failedRefresh {
                await store.refreshUpdates(restrict: store.currentRestrict)
            } else {
                await store.loadMoreUpdates(manual: manual)
            }
        }
    }
}

private struct UpdatesEmptyState: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.largeTitle)
                .foregroundColor(.gray)
            Text("暂无动态")
                .foregroundColor(.gray)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 50)
    }
}

/// 未登录时显示的占位视图
struct NotLoggedInView: View {
    let onLogin: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "person.crop.circle.badge.questionmark")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)

            VStack(spacing: 8) {
                Text("登录后查看动态")
                    .font(.title2)
                    .fontWeight(.semibold)

                Text("关注画师后，这里将显示他们的最新作品")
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
    NotLoggedInView(onLogin: {})
}

#Preview("动态空态") {
    UpdatesEmptyState()
}

#Preview("动态分页") {
    UpdatesPaginationFooter(store: UpdatesStore(), projection: UpdatesFeedProjection())
}

#Preview("Updates content") {
    let settings = UserSettingStore()
    return UpdatesFeedContent(
        store: UpdatesStore(),
        projection: UpdatesFeedProjection(),
        settingStore: settings,
        accountStore: AccountStore.shared,
        restrict: "public",
        contentType: .all,
        skeletonItemCount: 4
    )
    .environment(settings)
}
