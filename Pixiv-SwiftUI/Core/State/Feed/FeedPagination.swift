import Foundation
import Observation

@MainActor
@Observable
final class FeedPagination<Cursor: Hashable> {
    private(set) var next: Cursor?
    private(set) var generation: UInt = 0
    private(set) var isLoading = false
    private(set) var error: AppError?
    private(set) var isPaused = false
    private(set) var failedRefresh = false
    private(set) var hasLoaded = false
    private(set) var repeatedCursor = false
    @ObservationIgnored private var serial: UInt = 0
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var consumed = Set<Cursor>()
    @ObservationIgnored private var emptyPages = 0

    func beginRefresh() -> UInt {
        generation &+= 1
        return begin(refresh: true)
    }

    func beginAppend(manual: Bool = false) -> UInt? {
        guard next != nil, !isLoading, manual || (!isPaused && error == nil) else { return nil }
        if manual { emptyPages = 0 }
        return begin(refresh: false)
    }

    private func begin(refresh: Bool) -> UInt {
        serial &+= 1
        refreshing = refresh
        failedRefresh = false
        isLoading = true
        isPaused = false
        error = nil
        return serial
    }

    func isCurrent(_ token: UInt) -> Bool {
        isLoading && serial == token
    }

    func succeed(_ token: UInt, next cursor: Cursor?, added: Int) {
        guard isCurrent(token) else { return }
        if refreshing {
            consumed.removeAll(keepingCapacity: true)
            emptyPages = 0
        } else if let next {
            consumed.insert(next)
            emptyPages = added > 0 ? 0 : emptyPages + 1
        }
        hasLoaded = true
        repeatedCursor = cursor.map(consumed.contains) ?? false
        next = repeatedCursor ? nil : cursor
        isPaused = next != nil && emptyPages >= 2
        isLoading = false
    }

    func fail(_ token: UInt, error: Error) {
        guard isCurrent(token) else { return }
        isLoading = false
        guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
        failedRefresh = refreshing
        self.error = error as? AppError ?? .unknown(error)
    }

    func cancel() {
        guard isLoading else { return }
        isLoading = false
        serial &+= 1
    }

    func reset() {
        generation &+= 1
        serial &+= 1
        next = nil
        hasLoaded = false
        repeatedCursor = false
        error = nil
        failedRefresh = false
        isPaused = false
        isLoading = false
        emptyPages = 0
        consumed.removeAll()
    }
}

extension Array where Element: Identifiable {
    func uniqueFeedItems() -> Self {
        var ids = Set<Element.ID>(minimumCapacity: count)
        for (index, item) in enumerated() where !ids.insert(item.id).inserted {
            var result = Array(prefix(index))
            result.reserveCapacity(count)
            for candidate in dropFirst(index + 1) where ids.insert(candidate.id).inserted {
                result.append(candidate)
            }
            return result
        }
        return self
    }
}
