import SwiftUI

struct FollowingListView: View {
    @State private var store: FollowingListStore
    @State private var isRefreshing = false
    let userId: String
    @Environment(AccountStore.self) private var accountStore
    @State private var selectedRestrict: TypeFilterButton.RestrictType? = .publicAccess

    init(store: FollowingListStore, userId: String) {
        _store = State(initialValue: store)
        self.userId = userId
    }

    private var restrictString: String {
        selectedRestrict == .privateAccess ? "private" : "public"
    }

    private var effectiveUserId: String {
        accountStore.currentUserId.isEmpty ? userId : accountStore.currentUserId
    }

    var body: some View {
        GeometryReader { proxy in
            let columns = GridMetrics.users(containerWidth: proxy.size.width).columnCount
            ScrollView {
                VStack {
                    if store.pager.isLoading && store.following.isEmpty {
                        skeleton(columns: columns)
                    } else if store.following.isEmpty && store.pager.error == nil {
                        VStack(spacing: 16) {
                            Image(systemName: "person.slash")
                                .font(.system(size: 48))
                                .foregroundStyle(.secondary)
                            Text(String(localized: "暂无关注用户"))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 50)
                    } else if !store.following.isEmpty {
                        UserFeedGrid(users: store.following, columnCount: columns)
                    }
                    FeedFooter(pager: store.pager, count: store.following.count) { manual in
                        await store.loadMoreFollowing(manual: manual)
                    }
                }
            }
            .feedRefreshable { await refresh() }
        }
        .navigationTitle(String(localized: "关注"))
        .sensoryFeedback(.impact(weight: .medium), trigger: isRefreshing)
        .toolbar {
            ToolbarItem {
                BookmarkVisibilityToggle(selectedRestrict: $selectedRestrict, isAvailable: true)
            }
            #if os(macOS)
            ToolbarItem {
                RefreshButton(refreshAction: { await refresh() })
            }
            #endif
        }
        .task(id: "\(accountStore.accountGeneration):\(effectiveUserId):\(restrictString)") {
            await store.fetchFollowing(userId: effectiveUserId, restrict: restrictString)
        }
        .onReceive(NotificationCenter.default.publisher(for: .refreshCurrentPage)) { _ in
            Task { await refresh() }
        }
    }

    private func refresh() async {
        isRefreshing = true
        await store.refreshFollowing(userId: effectiveUserId, restrict: restrictString)
        isRefreshing = false
    }

    private func skeleton(columns: Int) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: columns), spacing: 16) {
            ForEach(0..<skeletonItemCount, id: \.self) { _ in SkeletonUserCard() }
        }
        .padding(16)
    }

    private var skeletonItemCount: Int {
        #if os(macOS)
        12
        #else
        6
        #endif
    }
}
