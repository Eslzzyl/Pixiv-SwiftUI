import Foundation
import Observation
import os.log

@MainActor
@Observable
class FollowingListStore {
    private(set) var following: [UserPreviews] = []
    let pager = FeedPagination<String>()
    private var currentUserId = ""
    private var currentRestrict = "public"

    private let api = PixivAPI.shared
    private let cache: CacheStorageProtocol = CacheManager.shared
    private let authSession: AuthSessionProtocol
    private let expiration: CacheExpiration = .minutes(5)

    init(authSession: AuthSessionProtocol = AccountStore.shared) {
        self.authSession = authSession
        NotificationCenter.default.addObserver(forName: .accountDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resetForAccountChange() }
        }
    }

    func fetchFollowing(userId: String, restrict: String? = nil, forceRefresh: Bool = false) async {
        let effectiveRestrict = restrict ?? currentRestrict
        if currentUserId != userId || currentRestrict != effectiveRestrict {
            pager.reset()
            following = []
            currentUserId = userId
            currentRestrict = effectiveRestrict
        } else if !forceRefresh && (pager.hasLoaded || pager.isLoading || pager.error != nil) {
            return
        }
        let accountGeneration = authSession.accountGeneration
        let accountId = authSession.currentUserId
        let cacheKey = "user_following_\(accountId)_\(userId)_\(effectiveRestrict)"
        let token = pager.beginRefresh()

        if !forceRefresh, let cached: ([UserPreviews], String?) = cache.get(forKey: cacheKey) {
            guard isCurrent(token, accountGeneration: accountGeneration, accountId: accountId) else { return }
            var seen = Set<String>()
            following = cached.0.filter { seen.insert($0.id).inserted }
            pager.succeed(token, next: cached.1, added: following.count)
            return
        }

        do {
            let (result, next) = try await api.userAPI.getUserFollowing(userId: userId, restrict: effectiveRestrict)
            try Task.checkCancellation()
            guard isCurrent(token, accountGeneration: accountGeneration, accountId: accountId) else { return }
            var seen = Set<String>()
            following = result.filter { seen.insert($0.id).inserted }
            pager.succeed(token, next: next, added: following.count)
            cache.set((following, next), forKey: cacheKey, expiration: expiration)
        } catch {
            guard isCurrent(token, accountGeneration: accountGeneration, accountId: accountId) else { return }
            pager.fail(token, error: error)
            AppLog.user.error("Failed to fetch following: \(error.localizedDescription, privacy: .public)")
        }
    }

    func refreshFollowing(userId: String, restrict: String? = nil) async {
        await fetchFollowing(userId: userId, restrict: restrict, forceRefresh: true)
    }

    func loadMoreFollowing(manual: Bool = false) async {
        if manual && pager.failedRefresh {
            await refreshFollowing(userId: currentUserId, restrict: currentRestrict)
            return
        }
        guard let next = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        let accountGeneration = authSession.accountGeneration
        let accountId = authSession.currentUserId
        do {
            let response: UserPreviewsResponse = try await api.fetchNext(urlString: next)
            try Task.checkCancellation()
            guard isCurrent(token, accountGeneration: accountGeneration, accountId: accountId) else { return }
            var seen = Set(following.map(\.id))
            let added = response.userPreviews.filter { seen.insert($0.id).inserted }
            following.append(contentsOf: added)
            pager.succeed(token, next: response.nextUrl, added: added.count)
        } catch {
            guard isCurrent(token, accountGeneration: accountGeneration, accountId: accountId) else { return }
            pager.fail(token, error: error)
            AppLog.user.error("Failed to load more following: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func resetForAccountChange() {
        pager.reset()
        following = []
        currentUserId = ""
    }

    private func isCurrent(_ token: UInt, accountGeneration: UInt, accountId: String) -> Bool {
        pager.isCurrent(token) && authSession.accountGeneration == accountGeneration && authSession.currentUserId == accountId
    }
}
