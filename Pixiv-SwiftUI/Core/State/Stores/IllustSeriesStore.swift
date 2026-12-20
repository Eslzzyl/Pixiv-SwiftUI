import Foundation
import Observation

@Observable
@MainActor
final class IllustSeriesStore {
    let seriesId: Int
    let pager = FeedPagination<String>()
    private(set) var seriesDetail: IllustSeriesDetail?
    private(set) var illusts: [Illusts] = []
    private let authSession: AuthSessionProtocol
    private let settingStore = UserSettingStore.shared

    init(seriesId: Int, authSession: AuthSessionProtocol = AccountStore.shared) {
        self.seriesId = seriesId
        self.authSession = authSession
        NotificationCenter.default.addObserver(forName: .accountDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resetForAccountChange() }
        }
    }

    func fetch() async {
        let token = pager.beginRefresh()
        let accountGeneration = authSession.accountGeneration
        let userId = authSession.currentUserId
        do {
            let response = try await PixivAPI.shared.illustAPI.getIllustSeries(seriesId: seriesId)
            guard isCurrent(token, accountGeneration: accountGeneration, userId: userId) else { return }
            var seen = Set<Int>()
            let items = response.illusts.map { $0.toDomain() }.filter { seen.insert($0.id).inserted }
            seriesDetail = response.illustSeriesDetail
            illusts = items
            pager.succeed(token, next: response.nextUrl, added: settingStore.filterIllusts(items).count)
        } catch {
            guard isCurrent(token, accountGeneration: accountGeneration, userId: userId) else { return }
            pager.fail(token, error: error)
        }
    }

    func loadMore(manual: Bool = false) async {
        guard let cursor = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        let accountGeneration = authSession.accountGeneration
        let userId = authSession.currentUserId
        do {
            let response = try await PixivAPI.shared.illustAPI.getIllustSeriesByURL(cursor)
            guard isCurrent(token, accountGeneration: accountGeneration, userId: userId) else { return }
            var seen = Set(illusts.map(\.id))
            let items = response.illusts.map { $0.toDomain() }.filter { seen.insert($0.id).inserted }
            illusts.append(contentsOf: items)
            pager.succeed(token, next: response.nextUrl, added: settingStore.filterIllusts(items).count)
        } catch {
            guard isCurrent(token, accountGeneration: accountGeneration, userId: userId) else { return }
            pager.fail(token, error: error)
        }
    }

    private func resetForAccountChange() {
        pager.reset()
        seriesDetail = nil
        illusts = []
        Task { await fetch() }
    }

    private func isCurrent(_ token: UInt, accountGeneration: UInt, userId: String) -> Bool {
        pager.isCurrent(token) && authSession.accountGeneration == accountGeneration && authSession.currentUserId == userId
    }
}
