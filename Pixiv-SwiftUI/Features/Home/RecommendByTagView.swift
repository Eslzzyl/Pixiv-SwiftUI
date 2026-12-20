import SwiftUI
import os.log

struct RecommendByTagView: View {
    let target: RecommendByTagTarget
    @State private var illusts: [Illusts] = []
    @State private var filteredIllusts: [Illusts] = []
    @State private var pager = FeedPagination<Int>()
    @Environment(UserSettingStore.self) private var settingStore
    @Environment(AccountStore.self) private var accountStore

    private func recalculateFilteredIllusts() {
        filteredIllusts = settingStore.filterIllusts(illusts)
    }

    private var skeletonItemCount: Int {
        #if os(macOS)
        32
        #else
        12
        #endif
    }

    var body: some View {
        GeometryReader { proxy in
            let metrics = GridMetrics(containerWidth: proxy.size.width, userSetting: settingStore.userSetting)
            ScrollView {
                VStack(spacing: 0) {
                    if !pager.hasLoaded && pager.error == nil {
                        SkeletonIllustWaterfallGrid(columnCount: metrics.columnCount, itemCount: skeletonItemCount, width: metrics.contentWidth)
                            .padding(.horizontal, metrics.horizontalInset)
                    } else {
                        IllustFeedGrid(items: filteredIllusts, metrics: metrics,
                            contextProvider: { filteredIllusts }, hasMore: { pager.next != nil },
                            loadMore: { await loadMore() },
                            shouldBlur: { settingStore.userSetting.shouldBlurIllust($0) })
                    }
                    FeedFooter(pager: pager, count: filteredIllusts.count) { manual in
                        if manual && (pager.next == nil || pager.failedRefresh) { await refresh() } else { await loadMore(manual: manual) }
                    }
                }
            }
            .feedRefreshable { await refresh() }
            .illustDetailNavigationSourceScope()
        }
        .task {
            if !pager.hasLoaded && !pager.isLoading && pager.error == nil { await refresh() }
        }
        .onChange(of: accountStore.accountGeneration) { _, _ in
            illusts = []
            filteredIllusts = []
            pager.reset()
            Task { await refresh() }
        }
        .onFilterSettingsChange(from: settingStore, perform: recalculateFilteredIllusts)
        .navigationTitle(target.tag)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .toolbar {
            ToolbarItem {
                NavigationLink(value: PixivNavigationRoute.search(SearchResultTarget(word: target.tag))) {
                    #if os(macOS)
                    Label(String(localized: "搜索该标签"), systemImage: "magnifyingglass")
                    #else
                    Image(systemName: "magnifyingglass")
                    #endif
                }
            }
            #if os(macOS)
            ToolbarItem { RefreshButton(refreshAction: { await refresh() }) }
            #endif
        }
    }

    private func refresh() async {
        let token = pager.beginRefresh()
        await fetchPage(start: 0, token: token, refresh: true)
    }

    private func loadMore(manual: Bool = false) async {
        guard let start = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        await fetchPage(start: start, token: token, refresh: false)
    }

    private func fetchPage(start: Int, token: UInt, refresh: Bool) async {
        let accountGeneration = accountStore.accountGeneration
        let owner = accountStore.currentUserId
        let end = min(start + 10, target.illustIds.count)
        do {
            var results: [Illusts] = []
            for index in start..<end {
                guard pager.isCurrent(token), accountStore.accountGeneration == accountGeneration else { return }
                try Task.checkCancellation()
                let detail = try await PixivAPI.shared.illustAPI.getIllustDetail(illustId: target.illustIds[index])
                results.append(detail)
            }
            try Task.checkCancellation()
            guard pager.isCurrent(token), accountStore.accountGeneration == accountGeneration,
                  accountStore.currentUserId == owner else { return }
            var ids = Set(refresh ? [] : illusts.map(\.id))
            let unique = results.filter { ids.insert($0.id).inserted }
            if refresh { illusts = unique } else { illusts.append(contentsOf: unique) }
            recalculateFilteredIllusts()
            pager.succeed(token, next: end < target.illustIds.count ? end : nil, added: unique.count)
        } catch {
            guard pager.isCurrent(token), accountStore.accountGeneration == accountGeneration,
                  accountStore.currentUserId == owner else { return }
            pager.fail(token, error: error)
        }
    }
}
