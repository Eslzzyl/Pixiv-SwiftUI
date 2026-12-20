import SwiftUI

/// 推荐页面
struct RecommendView: View {
    @State private var vm = RecommendViewModel()

    @State private var navigationRouter = PixivNavigationRouter()
    @State private var showProfilePanel = false

    @Environment(AccountStore.self) var accountStore
    @Environment(\.scenePhase) private var scenePhase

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
            FeedScrollView(refresh: vm.refreshAll) { metrics in
                RecommendHeader(vm: vm, accountStore: accountStore)
                RecommendIllustSection(vm: vm, metrics: metrics, skeletonItemCount: skeletonItemCount)
            }
            #if os(macOS)
            .background(Color(nsColor: .windowBackgroundColor))
            #else
            .background(Color(.systemBackground))
            #endif
            .navigationTitle(String(localized: "推荐"))
            .toolbar {
                ToolbarItem {
                    TypeFilterButton(
                        selectedType: $vm.contentType,
                        restrict: nil,
                        selectedRestrict: .constant(nil as TypeFilterButton.RestrictType?),
                        showAll: false,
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
                    RefreshButton(refreshAction: { await vm.refreshAll() })
                }
                #endif
            }
            .pixivNavigationDestinations(using: navigationRouter)
            .task { await vm.loadInitialIfNeeded() }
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
                                context: vm.filteredIllusts,
                                contextProvider: { vm.filteredIllusts },
                                hasMore: { vm.hasMoreData },
                                loadMore: { await vm.loadMoreData() }
                            )
                        )
                    }
                    accountStore.navigationRequest = nil
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .refreshCurrentPage)) { _ in
                Task {
                    await vm.refreshAll()
                }
            }
            .onChange(of: accountStore.accountGeneration) { _, _ in
                navigationRouter.popToRoot()
                vm.reset()
                Task { await vm.refreshAll() }
            }
            .onChange(of: vm.contentType) {
                vm.reset()
                Task { await vm.loadFirstPage(refresh: false) }
            }
            .environment(\.pixivNavigationRouter, navigationRouter)
        }
    }

}

private struct RecommendHeader: View {
    let vm: RecommendViewModel
    let accountStore: AccountStore

    var body: some View {
        VStack(spacing: 0) {
                if !vm.isLoggedIn {
                    LoginBannerView {
                        NotificationCenter.default.post(name: .showLoginSheet, object: nil)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }

                if vm.isLoggedIn {
                    RecommendPeopleAndTags(
                        vm: vm,
                        accountStore: accountStore
                    )
                }

                HStack {
                    Text(vm.contentType == .manga
                         ? String(localized: "漫画")
                         : (vm.isLoggedIn ? String(localized: "插画") : String(localized: "热门")))
                        .font(.headline)
                        .foregroundColor(.primary)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.top, 8)
                .padding(.bottom, 4)

        }
    }
}

private struct RecommendPeopleAndTags: View {
    let vm: RecommendViewModel
    let accountStore: AccountStore

    var body: some View {
        VStack(spacing: 0) {
            RecommendedArtistsList(
                recommendedUsers: vm.recommendedUsersStore.users,
                isLoadingRecommended: vm.recommendedUsersStore.isLoading
            )
            Spacer().frame(height: 16)

            if accountStore.isWebLoggedIn {
                RecommendTagGroupList(
                    tagGroups: vm.searchStore.recommendByTagGroups,
                    isLoading: vm.searchStore.isLoadingRecommendedTags
                )
            }
            Spacer().frame(height: 8)
        }
    }
}

private struct RecommendIllustSection: View {
    let vm: RecommendViewModel
    let metrics: GridMetrics
    let skeletonItemCount: Int
    @Environment(UserSettingStore.self) private var settings

    var body: some View {
        Group {
            if vm.filteredIllusts.isEmpty && !vm.loaded && vm.pagination.error == nil {
                SkeletonIllustWaterfallGrid(columnCount: metrics.columnCount, itemCount: skeletonItemCount,
                                            width: metrics.contentWidth)
                    .padding(.horizontal, metrics.horizontalInset)
                    .frame(minHeight: 400)
            } else {
                if !vm.filteredIllusts.isEmpty {
                    IllustFeedGrid(items: vm.filteredIllusts, metrics: metrics, expiration: DefaultCacheExpiration.recommend,
                                   contextProvider: { vm.filteredIllusts }, hasMore: { vm.hasMoreData },
                                   loadMore: { await vm.loadMoreData() }, shouldBlur: vm.shouldBlur,
                                   revision: vm.revision)
                } else if vm.pagination.error == nil && !vm.hasMoreData {
                    ContentUnavailableView("没有找到相关内容", systemImage: "photo.badge.exclamationmark")
                        .frame(minHeight: 300)
                }
                RecommendPaginationFooter(vm: vm)
            }
        }
        .onFilterSettingsChange(from: settings, perform: vm.recalculateFilteredIllusts)
    }
}

private struct RecommendPaginationFooter: View {
    let vm: RecommendViewModel

    var body: some View {
        let pager = vm.pagination
        FeedFooter(pager: pager, count: vm.filteredIllusts.count) { manual in
            if pager.failedRefresh {
                await vm.loadFirstPage(refresh: true)
            } else {
                await vm.loadMoreData(manual: manual)
            }
        }
    }
}

/// 登录引导横幅（嵌入在推荐页顶部）
struct LoginBannerView: View {
    let onLogin: () -> Void
    @Environment(ThemeManager.self) var themeManager

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "person.badge.clock")
                .font(.title2)
                .foregroundStyle(themeManager.currentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "游客模式"))
                    .font(.subheadline)
                    .fontWeight(.medium)
                Text(String(localized: "登录以保存收藏、关注画师"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(String(localized: "登录")) {
                onLogin()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: .rect(cornerRadius: 10))
    }
}

#Preview {
    RecommendView()
        .environment(UserSettingStore.shared)
        .environment(AccountStore.shared)
        .environment(ThemeManager(userSettingStore: .shared))
        .environment(BookmarkActionService.shared)
}

#Preview("推荐分页") {
    RecommendPaginationFooter(vm: RecommendViewModel())
}

#Preview("Recommendation header") {
    RecommendHeader(vm: RecommendViewModel(), accountStore: AccountStore.shared)
}

#Preview("Recommended people and tags") {
    RecommendPeopleAndTags(vm: RecommendViewModel(), accountStore: AccountStore.shared)
}

#Preview("Recommendation grid") {
    let settings = UserSettingStore()
    return RecommendIllustSection(vm: RecommendViewModel(settingStore: settings),
                                  metrics: GridMetrics(containerWidth: 360, userSetting: settings.userSetting),
                                  skeletonItemCount: 4)
        .environment(settings)
}
