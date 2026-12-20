import SwiftUI

struct IllustFeedGrid: View {
    let items: [Illusts]
    let metrics: GridMetrics
    let expiration: CacheExpiration?
    let contextProvider: IllustDetailNavigationContextProvider
    let hasMore: IllustDetailNavigationLoadingState
    let loadMore: IllustDetailNavigationLoadMore
    let shouldBlur: (Illusts) -> Bool
    let showsBookmarkCount: Bool
    let onBookmarkChanged: ((Illusts) -> Void)?
    let revision: UInt?

    @Environment(UserSettingStore.self) private var settings
    @Environment(ThemeManager.self) private var theme
    @State private var tracker = PrefetchTracker()

    init(items: [Illusts], metrics: GridMetrics, expiration: CacheExpiration? = DefaultCacheExpiration.illustDetail,
         contextProvider: @escaping IllustDetailNavigationContextProvider,
         hasMore: @escaping IllustDetailNavigationLoadingState, loadMore: @escaping IllustDetailNavigationLoadMore,
         shouldBlur: @escaping (Illusts) -> Bool, showsBookmarkCount: Bool = false,
         onBookmarkChanged: ((Illusts) -> Void)? = nil, revision: UInt? = nil) {
        self.items = items
        self.metrics = metrics
        self.expiration = expiration
        self.contextProvider = contextProvider
        self.hasMore = hasMore
        self.loadMore = loadMore
        self.shouldBlur = shouldBlur
        self.showsBookmarkCount = showsBookmarkCount
        self.onBookmarkChanged = onBookmarkChanged
        self.revision = revision
    }

    var body: some View {
        let quality = settings.userSetting.feedPreviewQuality
        let pageCount = settings.userSetting.listMultiPagePrefetchCount
        WaterfallGrid(data: items, metrics: metrics, aspectRatio: { $0.safeAspectRatio }, revision: revision) { item, width, index in
            IllustDetailNavigationLink(illust: item, context: items, contextProvider: contextProvider,
                                       hasMore: hasMore, loadMore: loadMore) {
                IllustCard(illust: item, columnWidth: width,
                           expiration: expiration, showsBookmarkCount: showsBookmarkCount, feedPreviewQuality: quality,
                           shouldBlur: shouldBlur(item), accentColor: theme.currentColor, onBookmarkChanged: onBookmarkChanged)
            }
            .buttonStyle(.plain)
            .onAppear {
                prefetchIllustsIfNeeded(from: item, in: items, quality: quality, multiPagePrefetchCount: pageCount,
                                        tracker: tracker, index: index, revision: revision)
            }
        }
        .padding(.horizontal, metrics.horizontalInset)
    }
}

#Preview {
    IllustFeedGrid(items: [], metrics: GridMetrics(containerWidth: 360, userSetting: nil),
                   contextProvider: { [] }, hasMore: { false }, loadMore: {}, shouldBlur: { _ in false })
        .environment(UserSettingStore.shared)
        .environment(ThemeManager(userSettingStore: .shared))
}
