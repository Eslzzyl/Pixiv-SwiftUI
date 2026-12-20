import Observation
import Foundation
import SwiftUI
import Combine
import os.log

@MainActor
@Observable
class UpdatesStore {
    private(set) var updatesRevision: UInt = 0
    var updates: [Illusts] = [] {
        didSet { updatesRevision &+= 1 }
    }
    var following: [UserPreviews] = []
    let updatesPager = FeedPagination<String>()
    let followingPager = FeedPagination<String>()
    var isLoadingUpdates: Bool { updatesPager.isLoading }
    var isLoadingFollowing: Bool { followingPager.isLoading }
    var nextUrlUpdates: String? { updatesPager.next }
    var nextUrlFollowing: String? { followingPager.next }
    var error: AppError? { updatesPager.error }
    var hasFetchedUpdates = false
    var hasFetchedFollowing = false
    var currentRestrict: String = "public"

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

    func fetchUpdates(forceRefresh: Bool = false, restrict: String? = nil) async {
        let userId = authSession.currentUserId
        let accountGeneration = authSession.accountGeneration
        let effectiveRestrict = restrict ?? currentRestrict
        let key = cacheKeyUpdates(restrict: effectiveRestrict, userId: userId)
        if effectiveRestrict != currentRestrict {
            updatesPager.reset()
            updates = []
            hasFetchedUpdates = false
        } else if !forceRefresh && updatesPager.isLoading {
            return
        }
        currentRestrict = effectiveRestrict
        let token = updatesPager.beginRefresh()
        if !forceRefresh, let cached: ([Illusts], String?) = cache.get(forKey: key) {
            var seen = Set<Int>()
            updates = cached.0.filter { seen.insert($0.id).inserted }
            hasFetchedUpdates = true
            updatesPager.succeed(token, next: cached.1, added: updates.count)
            return
        }
        do {
            let (items, next) = try await api.userAPI.getFollowIllusts(restrict: effectiveRestrict)
            guard updatesPager.isCurrent(token), isCurrentAccount(userId, accountGeneration), currentRestrict == effectiveRestrict else { return }
            try Task.checkCancellation()
            var seen = Set<Int>()
            updates = items.filter { seen.insert($0.id).inserted }
            hasFetchedUpdates = true
            updatesPager.succeed(token, next: next, added: updates.count)
            cache.set((updates, next), forKey: key, expiration: expiration)
        } catch {
            guard updatesPager.isCurrent(token), isCurrentAccount(userId, accountGeneration) else { return }
            hasFetchedUpdates = true
            updatesPager.fail(token, error: error)
        }
    }

    func refreshUpdates(restrict: String? = nil) async {
        async let fetch: Void = fetchUpdates(forceRefresh: true, restrict: restrict)
        async let delay: Void = Task.sleep(for: .milliseconds(500))
        _ = try? await (fetch, delay)
    }

    func loadMoreUpdates(manual: Bool = false) async {
        guard let next = updatesPager.next, let token = updatesPager.beginAppend(manual: manual) else { return }
        let userId = authSession.currentUserId
        let generation = authSession.accountGeneration
        let restrict = currentRestrict
        do {
            let response: IllustsResponseDTO = try await api.fetchNext(urlString: next)
            guard updatesPager.isCurrent(token), isCurrentAccount(userId, generation), currentRestrict == restrict else { return }
            try Task.checkCancellation()
            var seen = Set(updates.map(\.id))
            let added = response.illusts.map { $0.toDomain() }.filter { seen.insert($0.id).inserted }
            updates.append(contentsOf: added)
            updatesPager.succeed(token, next: response.nextUrl, added: added.count)
        } catch {
            guard updatesPager.isCurrent(token), isCurrentAccount(userId, generation) else { return }
            updatesPager.fail(token, error: error)
        }
    }

    func fetchFollowing(userId: String, forceRefresh: Bool = false) async {
        let generation = authSession.accountGeneration
        guard isCurrentAccount(userId, generation), forceRefresh || !followingPager.isLoading else { return }
        let token = followingPager.beginRefresh()
        let key = cacheKeyFollowing(userId: userId)
        if !forceRefresh, let cached: ([UserPreviews], String?) = cache.get(forKey: key) {
            var seen = Set<String>()
            following = cached.0.filter { seen.insert($0.id).inserted }
            hasFetchedFollowing = true
            followingPager.succeed(token, next: cached.1, added: following.count)
            return
        }
        do {
            let (items, next) = try await api.userAPI.getUserFollowing(userId: userId)
            guard followingPager.isCurrent(token), isCurrentAccount(userId, generation) else { return }
            try Task.checkCancellation()
            var seen = Set<String>()
            following = items.filter { seen.insert($0.id).inserted }
            hasFetchedFollowing = true
            followingPager.succeed(token, next: next, added: following.count)
            cache.set((following, next), forKey: key, expiration: expiration)
        } catch {
            guard followingPager.isCurrent(token), isCurrentAccount(userId, generation) else { return }
            hasFetchedFollowing = true
            followingPager.fail(token, error: error)
        }
    }

    func refreshFollowing(userId: String) async {
        async let fetch: Void = fetchFollowing(userId: userId, forceRefresh: true)
        async let delay: Void = Task.sleep(for: .milliseconds(500))
        _ = try? await (fetch, delay)
    }

    func loadMoreFollowing(manual: Bool = false) async {
        guard let next = followingPager.next, let token = followingPager.beginAppend(manual: manual) else { return }
        let userId = authSession.currentUserId
        let generation = authSession.accountGeneration
        do {
            let response: UserPreviewsResponse = try await api.fetchNext(urlString: next)
            guard followingPager.isCurrent(token), isCurrentAccount(userId, generation) else { return }
            try Task.checkCancellation()
            var seen = Set(following.map(\.id))
            let added = response.userPreviews.filter { seen.insert($0.id).inserted }
            following.append(contentsOf: added)
            followingPager.succeed(token, next: response.nextUrl, added: added.count)
        } catch {
            guard followingPager.isCurrent(token), isCurrentAccount(userId, generation) else { return }
            followingPager.fail(token, error: error)
        }
    }

    var cacheKeyUpdates: String { cacheKeyUpdates(restrict: currentRestrict) }
    func cacheKeyUpdates(restrict: String, userId: String? = nil) -> String {
        CacheManager.updatesKey(userId: "\(userId ?? authSession.currentUserId)_follow_\(restrict)")
    }
    func cacheKeyFollowing(userId: String) -> String { CacheManager.updatesKey(userId: userId) }

    private func invalidateForAccountChange() {
        updatesPager.reset()
        followingPager.reset()
        updates = []
        following = []
        hasFetchedUpdates = false
        hasFetchedFollowing = false
    }
    private func isCurrentAccount(_ userId: String, _ generation: UInt) -> Bool {
        authSession.accountGeneration == generation && authSession.currentUserId == userId
    }
}
