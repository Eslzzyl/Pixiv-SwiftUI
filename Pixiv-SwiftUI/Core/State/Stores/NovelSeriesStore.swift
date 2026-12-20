import Foundation
import Observation

@Observable
@MainActor
final class NovelSeriesStore {
    let seriesId: Int

    var seriesDetail: NovelSeriesDetail?
    var novels: [Novel] = []
    private let authSession: AuthSessionProtocol
    private var requestGeneration: UInt = 0
    let pager = FeedPagination<String>()

    init(seriesId: Int, authSession: AuthSessionProtocol = AccountStore.shared) {
        self.seriesId = seriesId
        self.authSession = authSession
        NotificationCenter.default.addObserver(
            forName: .accountDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resetForAccountChange()
            }
        }
    }

    func fetch() async {
        let token = pager.beginRefresh()
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId

        do {
            let response = try await PixivAPI.shared.novelAPI.getNovelSeries(seriesId: seriesId)
            guard pager.isCurrent(token), isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            seriesDetail = response.novelSeriesDetail
            novels = response.novels.uniqueFeedItems()
            pager.succeed(token, next: response.nextUrl, added: novels.count)
        } catch {
            guard pager.isCurrent(token), isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            pager.fail(token, error: error)
        }
    }

    func loadMore(manual: Bool = false) async {
        guard let nextUrl = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = authSession.accountGeneration
        let requestUserId = authSession.currentUserId

        do {
            let response = try await PixivAPI.shared.novelAPI.getNovelSeriesByURL(nextUrl)
            guard pager.isCurrent(token), isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            var seen = Set(novels.map(\.id))
            let added = response.novels.filter { seen.insert($0.id).inserted }
            novels.append(contentsOf: added)
            pager.succeed(token, next: response.nextUrl, added: added.count)
        } catch {
            guard pager.isCurrent(token), isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration, userId: requestUserId) else { return }
            pager.fail(token, error: error)
        }
    }

    private func resetForAccountChange() {
        requestGeneration &+= 1
        pager.reset()
        seriesDetail = nil
        novels = []
        Task { await fetch() }
    }

    private func isCurrentRequest(generation: UInt, accountGeneration: UInt, userId: String) -> Bool {
        self.requestGeneration == generation &&
            authSession.accountGeneration == accountGeneration &&
            authSession.currentUserId == userId
    }
}
