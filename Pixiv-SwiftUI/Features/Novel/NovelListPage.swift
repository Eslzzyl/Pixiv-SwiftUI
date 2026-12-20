import SwiftUI
import Combine

struct NovelListPage: View {
    let listType: NovelListType
    @State private var store = NovelStore()
    @State private var novels: [Novel] = []
    @State private var pager = FeedPagination<String>()
    @State private var pageTask: Task<Void, Never>?
    var accountStore: AccountStore = AccountStore.shared
    @Environment(UserSettingStore.self) private var settingStore

    @State private var selectedRestrict: TypeFilterButton.RestrictType? = .publicAccess

    init(listType: NovelListType) {
        self.listType = listType
        if case .bookmarks(_, let restrict) = listType, restrict == "private" {
            _selectedRestrict = State(initialValue: .privateAccess)
        }
    }

    private var filteredNovels: [Novel] {
        settingStore.filterNovels(novels)
    }

    private var shouldShowRestrictFilter: Bool {
        switch listType {
        case .bookmarks, .following:
            return true
        case .recommend:
            return false
        }
    }

    private var isBookmarkList: Bool {
        if case .bookmarks = listType {
            return true
        }
        return false
    }

    private var effectiveRestrict: String {
        switch listType {
        case .bookmarks, .following:
            return selectedRestrict == .privateAccess ? "private" : "public"
        case .recommend:
            return "public"
        }
    }

    private var effectiveListType: NovelListType {
        switch listType {
        case .recommend:
            return .recommend
        case .following:
            return .following
        case .bookmarks:
            return .bookmarks(userId: accountStore.currentUserId, restrict: effectiveRestrict)
        }
    }

    private func schedulePageTask(_ operation: @escaping @MainActor () async -> Void) {
        pageTask?.cancel()
        pageTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if pager.isLoading && novels.isEmpty {
                    LazyVStack(spacing: 0) {
                        ForEach(0..<5, id: \.self) { _ in
                            SkeletonNovelListCard()
                        }
                    }
                    .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                } else if novels.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "book.closed")
                            .font(.largeTitle)
                            .foregroundColor(.gray)
                        Text("暂无\(listType.title)")
                            .foregroundColor(.gray)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, 50)
                } else {
                    Group {
                        ForEach(filteredNovels) { novel in
                            NovelDetailNavigationLink(novel: novel) {
                                NovelListCard(
                                    novel: novel,
                                    onBookmarkChanged: isBookmarkList ? { novelId, isBookmarked in
                                        guard !isBookmarked else { return }
                                        novels.removeAll { $0.id == novelId }
                                        store.removeBookmark(novelId: novelId)
                                    } : nil
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                }

                FeedFooter(pager: pager, count: filteredNovels.count) { manual in
                    if pager.failedRefresh || pager.next == nil {
                        await refresh(forceRefresh: true)
                    } else {
                        await loadMore(manual: manual)
                    }
                }
            }
        }
        .feedRefreshable {
            await refresh(forceRefresh: true)
        }
        .navigationTitle(listType.title)
        .toolbar {
            if shouldShowRestrictFilter {
                ToolbarItem {
                    BookmarkVisibilityToggle(
                        selectedRestrict: $selectedRestrict,
                        isAvailable: shouldShowRestrictFilter
                    )
                }
            }
            #if os(macOS)
            ToolbarItem {
                RefreshButton(refreshAction: { await refresh(forceRefresh: true) })
            }
            #endif
        }
        .onChange(of: selectedRestrict) { _, _ in
            pager.reset()
            novels = []
            schedulePageTask {
                await refresh()
            }
        }
        .task {
            guard !pager.hasLoaded, !pager.isLoading, pager.error == nil else { return }
            await refresh()
        }
        .onChange(of: accountStore.accountGeneration) { _, _ in
            novels = []
            pager.reset()
            schedulePageTask {
                guard accountStore.isLoggedIn else { return }
                await refresh()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .refreshCurrentPage)) { _ in
            schedulePageTask {
                await refresh(forceRefresh: true)
            }
        }
        .onDisappear {
            pageTask?.cancel()
            pageTask = nil
        }
    }

    private func refresh(forceRefresh: Bool = false) async {
        let token = pager.beginRefresh()
        let account = accountStore.accountGeneration
        let list = effectiveListType
        let restrict = effectiveRestrict
        do {
            let result = try await store.fetchListPage(listType: list, restrict: restrict, forceRefresh: forceRefresh)
            guard pager.isCurrent(token), account == accountStore.accountGeneration else { return }
            novels = result.novels.uniqueFeedItems()
            store.cacheListPage(result, listType: list, restrict: restrict)
            pager.succeed(token, next: result.nextUrl, added: novels.count)
        } catch {
            guard pager.isCurrent(token), account == accountStore.accountGeneration else { return }
            pager.fail(token, error: error)
        }
    }

    private func loadMore(manual: Bool = false) async {
        guard let url = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        let account = accountStore.accountGeneration
        do {
            let result = try await store.fetchListPage(url: url)
            guard pager.isCurrent(token), account == accountStore.accountGeneration else { return }
            var seen = Set(novels.map(\.id))
            let added = result.novels.filter { seen.insert($0.id).inserted }
            novels.append(contentsOf: added)
            pager.succeed(token, next: result.nextUrl, added: added.count)
        } catch {
            guard pager.isCurrent(token), account == accountStore.accountGeneration else { return }
            pager.fail(token, error: error)
        }
    }
}

#Preview {
    NavigationStack {
        NovelListPage(listType: .recommend)
    }
}
