import Foundation
import Observation
import os.log

@MainActor
@Observable
class RecommendedUsersStore {
    private(set) var users: [UserPreviews] = []
    let pager = FeedPagination<String>()
    var isLoading: Bool { pager.isLoading }

    private let api = PixivAPI.shared
    private let authSession: AuthSessionProtocol
    private let cache: CacheStorageProtocol = CacheManager.shared
    private let expiration: CacheExpiration = .minutes(5)

    init(authSession: AuthSessionProtocol = AccountStore.shared) {
        self.authSession = authSession
        NotificationCenter.default.addObserver(forName: .accountDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.invalidateForAccountChange() }
        }
    }

    private func invalidateForAccountChange() {
        pager.reset()
        users = []
    }

    func fetchUsers(forceRefresh: Bool = false) async {
        let accountGeneration = authSession.accountGeneration
        let accountId = authSession.currentUserId
        let cacheKey = "recommended_users_list_\(accountId)"
        let token = pager.beginRefresh()

        if !forceRefresh, let cached: ([UserPreviews], String?) = cache.get(forKey: cacheKey) {
            guard isCurrent(token, accountGeneration: accountGeneration, accountId: accountId) else { return }
            var seen = Set<String>()
            users = cached.0.filter { seen.insert($0.id).inserted }
            pager.succeed(token, next: cached.1, added: users.count)
            return
        }

        do {
            let (result, next) = try await api.userAPI.getRecommendedUsers()
            try Task.checkCancellation()
            guard isCurrent(token, accountGeneration: accountGeneration, accountId: accountId) else { return }
            var seen = Set<String>()
            users = result.filter { seen.insert($0.id).inserted }
            pager.succeed(token, next: next, added: users.count)
            cache.set((users, next), forKey: cacheKey, expiration: expiration)
        } catch {
            guard isCurrent(token, accountGeneration: accountGeneration, accountId: accountId) else { return }
            pager.fail(token, error: error)
            AppLog.user.error("Failed to fetch recommended users: \(error.localizedDescription, privacy: .public)")
        }
    }

    func refreshUsers() async {
        await fetchUsers(forceRefresh: true)
    }

    func loadMoreUsers(manual: Bool = false) async {
        if manual && pager.failedRefresh {
            await refreshUsers()
            return
        }
        guard let next = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        let accountGeneration = authSession.accountGeneration
        let accountId = authSession.currentUserId
        do {
            let response: UserPreviewsResponse = try await api.fetchNext(urlString: next)
            try Task.checkCancellation()
            guard isCurrent(token, accountGeneration: accountGeneration, accountId: accountId) else { return }
            var seen = Set(users.map(\.id))
            let added = response.userPreviews.filter { seen.insert($0.id).inserted }
            users.append(contentsOf: added)
            pager.succeed(token, next: response.nextUrl, added: added.count)
        } catch {
            guard isCurrent(token, accountGeneration: accountGeneration, accountId: accountId) else { return }
            pager.fail(token, error: error)
            AppLog.user.error("Failed to load more recommended users: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func isCurrent(_ token: UInt, accountGeneration: UInt, accountId: String) -> Bool {
        pager.isCurrent(token) && authSession.accountGeneration == accountGeneration && authSession.currentUserId == accountId
    }
}
