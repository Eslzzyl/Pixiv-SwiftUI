import SwiftUI

struct NovelRankingPage: View {
    @State private var store = NovelStore()
    @State private var selectedMode: NovelRankingMode = .day
    @State private var pager = FeedPagination<String>()
    @State private var results: [Novel] = []
    @Environment(AccountStore.self) private var accountStore
    @Environment(UserSettingStore.self) private var settings

    private var filtered: [Novel] { settings.filterNovels(results) }

    private func refresh(forceRefresh: Bool = false) async {
        let token = pager.beginRefresh()
        let mode = selectedMode
        let account = accountStore.accountGeneration
        do {
            let result = try await store.fetchRankingPage(mode: mode, forceRefresh: forceRefresh)
            guard pager.isCurrent(token), mode == selectedMode, account == accountStore.accountGeneration else { return }
            results = result.novels.uniqueFeedItems()
            store.cacheRankingPage(result, mode: mode)
            pager.succeed(token, next: result.nextUrl, added: results.count)
        } catch {
            guard pager.isCurrent(token), mode == selectedMode, account == accountStore.accountGeneration else { return }
            pager.fail(token, error: error)
        }
    }

    private func loadMore(manual: Bool) async {
        guard let url = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        let mode = selectedMode
        let account = accountStore.accountGeneration
        do {
            let result = try await store.fetchRankingPage(mode: mode, url: url)
            guard pager.isCurrent(token), mode == selectedMode, account == accountStore.accountGeneration else { return }
            var seen = Set(results.map(\.id))
            let added = result.novels.filter { seen.insert($0.id).inserted }
            results.append(contentsOf: added)
            pager.succeed(token, next: result.nextUrl, added: added.count)
        } catch {
            guard pager.isCurrent(token), mode == selectedMode, account == accountStore.accountGeneration else { return }
            pager.fail(token, error: error)
        }
    }

    init(initialMode: NovelRankingMode? = nil) {
        _selectedMode = State(initialValue: initialMode ?? .day)
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                Picker(String(localized: "排行类别"), selection: $selectedMode) {
                    ForEach(NovelRankingMode.allCases) { mode in
                        Text(mode.title)
                            .tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding()

                if pager.isLoading && results.isEmpty {
                    ForEach(0..<5, id: \.self) { _ in SkeletonNovelListCard() }
                } else {
                    ForEach(filtered) { novel in
                        NovelDetailNavigationLink(novel: novel) { NovelRankingListRow(novel: novel) }
                            .buttonStyle(.plain)
                    }
                    FeedFooter(pager: pager, count: filtered.count) { manual in
                        if pager.failedRefresh || pager.next == nil { await refresh(forceRefresh: true) } else { await loadMore(manual: manual) }
                    }
                }
            }
        }
        .navigationTitle(String(localized: "小说排行"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .task {
            if !pager.hasLoaded && !pager.isLoading && pager.error == nil { await refresh() }
        }
        .feedRefreshable {
            await refresh(forceRefresh: true)
        }
        .onChange(of: selectedMode) { _, _ in
            pager.reset()
            results = []
            Task { await refresh() }
        }
        .onChange(of: accountStore.accountGeneration) { _, _ in
            results = []
            pager.reset()
            Task { await refresh() }
        }
        .toolbar {
            #if os(macOS)
            ToolbarItem {
                RefreshButton(refreshAction: { await refresh(forceRefresh: true) })
            }
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .refreshCurrentPage)) { _ in
            Task {
                await refresh(forceRefresh: true)
            }
        }
    }
}

struct NovelRankingListRow: View {
    let novel: Novel

    var body: some View {
        NovelInfoTableRow(
            novel: novel,
            detailStyle: .author,
            showsBookmarkSummary: true,
            bookmarkSummaryText: NumberFormatter.formatCount(novel.totalBookmarks)
        )
    }
}

#Preview {
    NavigationStack {
        NovelRankingPage()
    }
}
