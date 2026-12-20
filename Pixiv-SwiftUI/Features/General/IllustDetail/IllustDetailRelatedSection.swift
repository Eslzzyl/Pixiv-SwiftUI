import SwiftUI

@MainActor
@Observable
final class RelatedIllustStore {
    let pager = FeedPagination<String>()
    private(set) var illusts: [Illusts] = []
    private let illustId: Int
    private let accountStore: AccountStore
    private let settingStore: UserSettingStore
    private let api: PixivAPI

    init(illustId: Int, accountStore: AccountStore, settingStore: UserSettingStore, api: PixivAPI) {
        self.illustId = illustId
        self.accountStore = accountStore
        self.settingStore = settingStore
        self.api = api
    }

    func reset() {
        pager.reset()
        illusts = []
    }

    func fetch() async {
        let token = pager.beginRefresh()
        let accountGeneration = accountStore.accountGeneration
        let userId = accountStore.currentUserId
        do {
            let response = try await api.illustAPI.getRelatedIllusts(illustId: illustId)
            guard pager.isCurrent(token), accountStore.accountGeneration == accountGeneration,
                  accountStore.currentUserId == userId else { return }
            var seen: Set<Int> = [illustId]
            let items = response.illusts.filter { seen.insert($0.id).inserted }
            illusts = items
            pager.succeed(token, next: response.nextUrl, added: settingStore.filterIllusts(items).count)
        } catch {
            guard pager.isCurrent(token), accountStore.accountGeneration == accountGeneration,
                  accountStore.currentUserId == userId else { return }
            pager.fail(token, error: error)
        }
    }

    func loadMore(manual: Bool = false) async {
        guard let cursor = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        let accountGeneration = accountStore.accountGeneration
        let userId = accountStore.currentUserId
        do {
            let response = try await api.illustAPI.getIllustsByURL(cursor)
            guard pager.isCurrent(token), accountStore.accountGeneration == accountGeneration,
                  accountStore.currentUserId == userId else { return }
            var seen = Set(illusts.map(\.id))
            seen.insert(illustId)
            let items = response.illusts.filter { seen.insert($0.id).inserted }
            illusts.append(contentsOf: items)
            pager.succeed(token, next: response.nextUrl, added: settingStore.filterIllusts(items).count)
        } catch {
            guard pager.isCurrent(token), accountStore.accountGeneration == accountGeneration,
                  accountStore.currentUserId == userId else { return }
            pager.fail(token, error: error)
        }
    }
}

struct IllustDetailRelatedSection: View {
    let isLoggedIn: Bool
    let store: RelatedIllustStore
    let width: CGFloat
    @Environment(UserSettingStore.self) private var settingStore
    @State private var isNearViewport = false

    private var filteredIllusts: [Illusts] { settingStore.filterIllusts(store.illusts) }
    private var metrics: GridMetrics { GridMetrics(containerWidth: width, userSetting: settingStore.userSetting) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider().padding(.horizontal).padding(.bottom, 8)
            Text("相关推荐")
                .font(.headline)
                .foregroundColor(.secondary)
                .padding(.horizontal)
                .onGeometryChange(for: Bool.self) { proxy in
                    let frame = proxy.frame(in: .scrollView)
                    guard let bounds = proxy.bounds(of: .scrollView) else { return false }
                    return frame.minY < bounds.height + 400 && frame.maxY > -400
                } action: { near in
                    isNearViewport = near
                    if near { loadInitialIfNeeded() }
                }

            if !isLoggedIn {
                Text("请登录后查看相关推荐")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 150)
            } else if !store.pager.hasLoaded && store.pager.isLoading {
                SkeletonIllustWaterfallGrid(columnCount: metrics.columnCount, itemCount: metrics.columnCount * 2, aspectRatio: 1.0, width: metrics.contentWidth)
                    .padding(.horizontal, metrics.horizontalInset)
                    .frame(minHeight: 300)
            } else if !store.pager.hasLoaded, let error = store.pager.error {
                ErrorStateView(message: error.localizedDescription) { Task { await store.fetch() } }
                    .frame(minHeight: 300)
            } else if store.pager.hasLoaded {
                if filteredIllusts.isEmpty {
                    Text(store.illusts.isEmpty ? "暂无相关推荐" : "由于设置，部分内容已被过滤")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 150)
                } else {
                    IllustFeedGrid(items: filteredIllusts, metrics: metrics,
                                   contextProvider: { settingStore.filterIllusts(store.illusts) },
                                   hasMore: { store.pager.next != nil },
                                   loadMore: { await store.loadMore() },
                                   shouldBlur: { settingStore.userSetting.shouldBlurIllust($0) })
                }
                FeedFooter(pager: store.pager, count: filteredIllusts.count) { manual in
                    await store.loadMore(manual: manual)
                }
            }
        }
        .frame(width: width, alignment: .leading)
        .padding(.bottom, 30)
        .onChange(of: isLoggedIn) { _, _ in loadInitialIfNeeded() }
        .onChange(of: store.pager.generation) { _, _ in loadInitialIfNeeded() }
    }

    private func loadInitialIfNeeded() {
        guard isNearViewport, isLoggedIn, !store.pager.hasLoaded, !store.pager.isLoading, store.pager.error == nil else { return }
        Task {
            guard isNearViewport, !store.pager.hasLoaded, !store.pager.isLoading else { return }
            await store.fetch()
        }
    }
}

#Preview {
    let settings = UserSettingStore.shared
    let store = RelatedIllustStore(illustId: 1, accountStore: .shared, settingStore: settings, api: .shared)
    return IllustDetailRelatedSection(isLoggedIn: false, store: store, width: 360)
        .environment(settings)
}
