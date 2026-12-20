import SwiftUI

struct BookmarksPage: View {
    @State private var store = BookmarksStore()
    @State private var showProfilePanel = false
    @State private var navigationRouter = PixivNavigationRouter()
    @State private var contentType: TypeFilterButton.ContentType = .all
    @State private var selectedRestrict: TypeFilterButton.RestrictType? = .publicAccess
    @State private var cacheFilter: BookmarkCacheFilter = .all
    @Environment(UserSettingStore.self) var settingStore
    @Environment(ThemeManager.self) var themeManager
    @Environment(\.scenePhase) private var scenePhase
    var accountStore: AccountStore = AccountStore.shared
    @State private var bookmarkCacheStore = BookmarkCacheStore.shared

    var initialRestrict: String?
    @State private var prefetchTracker = PrefetchTracker()
    @State private var filteredBookmarksCache: [Illusts] = []
    @State private var blurredIDs: Set<Int> = []
    @State private var displayItems: [BookmarkDisplayItem] = []
    @State private var records: [Int: BookmarkCache] = [:]
    @State private var deletedItems: [BookmarkDisplayItem] = []

    private var isCacheEnabled: Bool {
        settingStore.userSetting.bookmarkCacheEnabled
    }

    private var isDeletedMode: Bool { isCacheEnabled && cacheFilter == .deleted }

    private var currentFilteredBookmarks: [Illusts] {
        let base = settingStore.filterIllusts(store.bookmarks)
        switch contentType {
        case .all:
            return base
        case .illust:
            return base.filter { $0.type != "manga" }
        case .manga:
            return base.filter { $0.type == "manga" }
        }
    }

    private func recalculateCaches() {
        filteredBookmarksCache = isDeletedMode ? [] : currentFilteredBookmarks
        var blurred = Set(filteredBookmarksCache.lazy.filter { settingStore.userSetting.shouldBlurIllust($0) }.map(\.id))
        var result = filteredBookmarksCache.map(BookmarkDisplayItem.normal)
        if isCacheEnabled && cacheFilter != .normal {
            for item in deletedItems {
                guard case let .deleted(illust, record) = item,
                      record.bookmarkRestrict == store.bookmarkRestrict else { continue }
                if contentType == .manga && !illust.isManga { continue }
                if contentType == .illust && illust.isManga { continue }
                if settingStore.userSetting.shouldBlurIllust(illust) { blurred.insert(illust.id) }
                result.append(item)
            }
        }
        blurredIDs = blurred
        displayItems = result
    }

    private func loadMoreForDetail() async {
        guard !isDeletedMode else { return }
        await store.loadMoreBookmarks()
        guard !Task.isCancelled else { return }
        recalculateCaches()
    }

    private var filteredBookmarks: [Illusts] {
        filteredBookmarksCache
    }

    private func updateRecords() {
        var index: [Int: BookmarkCache] = [:]
        var deleted: [BookmarkDisplayItem] = []
        if isCacheEnabled {
            let owner = accountStore.currentUserId
            for record in bookmarkCacheStore.cachedBookmarks where record.ownerId == owner {
                guard index[record.illustId] == nil else { continue }
                index[record.illustId] = record
                if record.isDeleted, let item = record.getIllust(), !settingStore.filterIllusts([item]).isEmpty {
                    deleted.append(.deleted(item, record))
                }
            }
        }
        records = index
        deletedItems = deleted
        recalculateCaches()
    }

    private func refresh() async {
        if isDeletedMode {
            bookmarkCacheStore.loadCachedBookmarks(for: accountStore.currentUserId)
        } else {
            await store.refreshBookmarks()
        }
    }

    private var isLoggedIn: Bool {
        accountStore.isLoggedIn
    }

    private var restrictType: TypeFilterButton.RestrictType? {
        initialRestrict == nil ? .publicAccess : nil
    }

    private var skeletonItemCount: Int {
        #if os(macOS)
        32
        #else
        12
        #endif
    }

    @ViewBuilder
    private var filterButton: some View {
        if isCacheEnabled {
            TypeFilterButton(
                selectedType: $contentType,
                restrict: restrictType,
                selectedRestrict: $selectedRestrict,
                cacheFilter: Binding<BookmarkCacheFilter?>(
                    get: { self.cacheFilter },
                    set: { self.cacheFilter = $0 ?? .all }
                ),
                showRestrict: false
            )
            .menuIndicator(.hidden)
        } else {
            TypeFilterButton(
                selectedType: $contentType,
                restrict: restrictType,
                selectedRestrict: $selectedRestrict,
                cacheFilter: .constant(nil),
                showRestrict: false
            )
            .menuIndicator(.hidden)
        }
    }

    private var bookmarksContent: some View {
        FeedScrollView(refresh: refresh) { metrics in
                    if !isDeletedMode && store.isLoadingBookmarks && store.bookmarks.isEmpty {
                        SkeletonIllustWaterfallGrid(
                            columnCount: metrics.columnCount,
                            itemCount: skeletonItemCount,
                            width: metrics.contentWidth
                        )
                        .padding(.horizontal, metrics.horizontalInset)
                        .frame(minHeight: 400)
                        .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                    } else if displayItems.isEmpty && (isDeletedMode || (store.nextUrlBookmarks == nil && store.error == nil)) {
                        VStack(spacing: 16) {
                            Image(systemName: "bookmark.slash")
                                .font(.largeTitle)
                                .foregroundColor(.gray)
                            Text(String(localized: "暂无收藏"))
                                .foregroundColor(.gray)
                        }
                        .frame(maxWidth: .infinity, minHeight: 400)
                        .padding(.top, 50)
                    } else {
                        WaterfallGrid(data: displayItems, metrics: metrics, aspectRatio: { $0.aspectRatio }) { item, width, index in
                            bookmarkItemView(item: item, columnWidth: width, index: index)
                        }
                        .padding(.horizontal, metrics.horizontalInset)
                    }
                    if !isDeletedMode && (!store.bookmarks.isEmpty || !store.isLoadingBookmarks) {
                        FeedFooter(pager: store.pager, count: filteredBookmarks.count) { manual in
                            if store.pager.failedRefresh {
                                await store.refreshBookmarks()
                            } else {
                                await store.loadMoreBookmarks(manual: manual)
                            }
                        }
                    }
        }
            .navigationTitle(initialRestrict == nil ? String(localized: "收藏") : (initialRestrict == "public" ? String(localized: "公开收藏") : String(localized: "非公开收藏")))
            .pixivNavigationDestinations(using: navigationRouter)
            .onChange(of: accountStore.navigationRequest, initial: true) { _, newValue in
                if let request = newValue {
                    switch request {
                    case .userDetail(let userId):
                        navigationRouter.push(.user(id: userId))
                    case .illustDetail(let illust):
                        navigationRouter.push(
                            IllustDetailNavigationSessionStore.shared.makeRoute(
                                illust: illust,
                                context: filteredBookmarks,
                                contextProvider: { filteredBookmarksCache },
                                hasMore: { !isDeletedMode && store.nextUrlBookmarks != nil },
                                loadMore: loadMoreForDetail
                            )
                        )
                    }
                    accountStore.navigationRequest = nil
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .refreshCurrentPage)) { _ in
                if isLoggedIn { Task { await refresh() } }
            }
    }

    var body: some View {
        @Bindable var navigationRouter = navigationRouter

        return NavigationStack(path: $navigationRouter.path) {
            Group {
                if !isLoggedIn {
                    BookmarksNotLoggedInView(onLogin: {
                        NotificationCenter.default.post(name: .showLoginSheet, object: nil)
                    })
                } else {
                    bookmarksContent
                }
            }
            .toolbar {
                ToolbarItem {
                    BookmarkVisibilityToggle(
                        selectedRestrict: $selectedRestrict,
                        isAvailable: restrictType != nil
                    )
                }
                #if os(iOS)
                if #available(iOS 26.0, *) {
                    ToolbarSpacer(.fixed)
                }
                #endif
                ToolbarItem {
                    filterButton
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
                        await refresh()
                    })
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
            .onChange(of: selectedRestrict) { _, newValue in
                let restrict = newValue == .publicAccess ? "public" : "private"
                store.cancelCurrentFetch()
                store.bookmarks = []
                store.bookmarkRestrict = restrict
                recalculateCaches()
                Task {
                    await store.fetchBookmarks(userId: accountStore.currentAccount?.userId ?? "")
                }
            }
            .onChange(of: accountStore.accountGeneration) { _, _ in
                navigationRouter.popToRoot()
                store.cancelCurrentFetch()
                store.bookmarks = []
                if isLoggedIn {
                    bookmarkCacheStore.loadCachedBookmarks(for: accountStore.currentUserId)
                    Task {
                        await store.fetchBookmarks(userId: accountStore.currentAccount?.userId ?? "")
                    }
                } else {
                    bookmarkCacheStore.cachedBookmarks = []
                }
            }
            .onChange(of: contentType) { _, _ in
                recalculateCaches()
            }
            .onChange(of: store.bookmarksRevision) { _, _ in
                recalculateCaches()
            }
            .onChange(of: bookmarkCacheStore.recordsVersion) { updateRecords() }
            .onChange(of: cacheFilter) { recalculateCaches() }
            .onChange(of: isCacheEnabled) { updateRecords() }
            .onAppear {
                if let initialRestrict { store.bookmarkRestrict = initialRestrict }
                if isLoggedIn, isCacheEnabled {
                    bookmarkCacheStore.loadCachedBookmarks(for: accountStore.currentUserId)
                } else {
                    recalculateCaches()
                }
            }
            .task {
                guard isLoggedIn else { return }
                guard !store.pager.hasLoaded, !store.pager.isLoading, store.pager.error == nil else { return }
                if let initialRestrict { store.bookmarkRestrict = initialRestrict }
                await store.fetchBookmarks(userId: accountStore.currentUserId)
            }
            .onFilterSettingsChange(from: settingStore, perform: updateRecords)
            .environment(\.pixivNavigationRouter, navigationRouter)
        }
    }

    @ViewBuilder
    private func bookmarkItemView(item: BookmarkDisplayItem, columnWidth: CGFloat, index: Int) -> some View {
        switch item {
        case .normal(let illust):
            IllustDetailNavigationLink(
                illust: illust,
                context: filteredBookmarks,
                contextProvider: { filteredBookmarksCache },
                hasMore: { !isDeletedMode && store.nextUrlBookmarks != nil },
                loadMore: loadMoreForDetail
            ) {
                bookmarkCardView(illust: illust, columnWidth: columnWidth, isDeleted: false)
            }
            .buttonStyle(.plain)
            .onAppear {
                prefetchIllustsIfNeeded(from: illust, in: filteredBookmarks, quality: settingStore.userSetting.feedPreviewQuality,
                                        multiPagePrefetchCount: settingStore.userSetting.listMultiPagePrefetchCount,
                                        tracker: prefetchTracker, index: index, revision: store.pager.generation)
            }
        case .deleted(let illust, let cache):
            bookmarkCardView(illust: illust, columnWidth: columnWidth, isDeleted: true, cache: cache)
                .onTapGesture {
                    navigationRouter.push(.deletedBookmark(illustID: cache.illustId, ownerID: cache.ownerId))
                }
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    navigationRouter.push(.deletedBookmark(illustID: cache.illustId, ownerID: cache.ownerId))
                }
        }
    }

    @ViewBuilder
    private func bookmarkCardView(illust: Illusts, columnWidth: CGFloat, isDeleted: Bool, cache: BookmarkCache? = nil) -> some View {
        let presentation = BookmarkPresentation(record: cache ?? records[illust.id], isDeleted: isDeleted, enabled: isCacheEnabled)
        IllustCard(
            illust: illust,
            bookmark: presentation,
            columnWidth: columnWidth,
            expiration: DefaultCacheExpiration.bookmarks,
            feedPreviewQuality: settingStore.userSetting.feedPreviewQuality,
            shouldBlur: blurredIDs.contains(illust.id),
            accentColor: themeManager.currentColor,
            onBookmarkChanged: isDeleted ? nil : { changedIllust in
                guard !changedIllust.isBookmarked else { return }
                store.removeBookmark(illustId: changedIllust.id)
            }
        )
    }
}

struct BookmarksNotLoggedInView: View {
    let onLogin: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "bookmark")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)

            VStack(spacing: 8) {
                Text(String(localized: "登录后查看收藏"))
                    .font(.title2)
                    .fontWeight(.semibold)

                Text(String(localized: "收藏喜欢的作品，随时随地浏览"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button(action: onLogin) {
                Text(String(localized: "立即登录"))
                    .frame(maxWidth: 200)
            }
            .buttonStyle(.borderedProminent)

            Spacer()
        }
        .padding()
    }
}

/// 收藏展示项
enum BookmarkDisplayItem: Identifiable, Hashable {
    case normal(Illusts)
    case deleted(Illusts, BookmarkCache)

    var id: Int {
        switch self {
        case .normal(let illust):
            return illust.id
        case .deleted(let illust, _):
            return illust.id + 1_000_000_000
        }
    }

    var aspectRatio: CGFloat {
        switch self {
        case .normal(let illust), .deleted(let illust, _):
            return illust.safeAspectRatio
        }
    }

    static func == (lhs: BookmarkDisplayItem, rhs: BookmarkDisplayItem) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
