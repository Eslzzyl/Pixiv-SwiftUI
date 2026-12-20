import SwiftUI

struct RecommendedUsersListView: View {
    @State private var store: RecommendedUsersStore
    @State private var isRefreshing = false
    @Environment(AccountStore.self) private var accountStore

    init(store: RecommendedUsersStore = RecommendedUsersStore()) {
        _store = State(initialValue: store)
    }

    var body: some View {
        GeometryReader { proxy in
            let columns = GridMetrics.users(containerWidth: proxy.size.width).columnCount
            ScrollView {
                VStack {
                    if store.isLoading && store.users.isEmpty {
                        skeleton(columns: columns)
                    } else if store.users.isEmpty && store.pager.error == nil {
                        VStack(spacing: 16) {
                            Image(systemName: "person.slash")
                                .font(.system(size: 48))
                                .foregroundStyle(.secondary)
                            Text(String(localized: "暂无推荐画师"))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 50)
                    } else if !store.users.isEmpty {
                        UserFeedGrid(users: store.users, columnCount: columns)
                    }
                    FeedFooter(pager: store.pager, count: store.users.count) { manual in
                        await store.loadMoreUsers(manual: manual)
                    }
                }
            }
            .feedRefreshable { await refresh() }
        }
        .navigationTitle(String(localized: "推荐画师"))
        .sensoryFeedback(.impact(weight: .medium), trigger: isRefreshing)
        .task(id: accountStore.accountGeneration) {
            if !store.pager.hasLoaded && !store.isLoading && store.pager.error == nil { await store.fetchUsers() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .refreshCurrentPage)) { _ in
            Task { await refresh() }
        }
        #if os(macOS)
        .toolbar {
            ToolbarItem {
                RefreshButton(refreshAction: { await refresh() })
            }
        }
        #endif
    }

    private func refresh() async {
        isRefreshing = true
        await store.refreshUsers()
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

#Preview {
    NavigationStack { RecommendedUsersListView() }
}
