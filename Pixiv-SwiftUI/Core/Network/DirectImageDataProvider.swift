import Foundation
import Kingfisher
import os.log

enum PixivImageRequestLogContext {
    nonisolated static func kind(for url: URL) -> String {
        if PixivNetworkConfiguration.isOriginalImageURL(url) {
            return "original"
        }
        if url.path.contains("/c/250x250_") || url.path.contains("/c/540x540_") {
            return "thumbnail"
        }
        if url.path.contains("/c/") {
            return "list-large"
        }
        return "image"
    }

    nonisolated static func role(for priority: Float) -> String {
        if priority <= ImageRequestPriority.background {
            return "background"
        }
        if priority <= ImageRequestPriority.prefetch {
            return "prefetch"
        }
        if priority >= ImageRequestPriority.visible {
            return "visible"
        }
        return "default"
    }

    nonisolated static func key(for url: URL) -> String {
        String(url.absoluteString.hashValue, radix: 16)
    }

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError {
            return true
        }
        if let urlError = error as? URLError {
            return urlError.code == .cancelled
        }
        return false
    }
}

actor PixivImageRequestPriorityState {
    private var priority: Float
    private var promotionHandlers: [UUID: @Sendable (Float) async -> Void] = [:]

    init(priority: Float) {
        self.priority = priority
    }

    func promote(to priority: Float) async {
        guard priority > self.priority else { return }
        self.priority = priority
        if priority >= ImageRequestPriority.visible {
            await PixivVisibleImageActivity.shared.resumeImage(self)
        }
        let handlers = Array(promotionHandlers.values)
        for handler in handlers {
            await handler(priority)
        }
    }

    @discardableResult
    func observePromotions(
        after initial: Float,
        _ handler: @escaping @Sendable (Float) async -> Void
    ) async -> UUID {
        let observerID = UUID()
        promotionHandlers[observerID] = handler
        if priority > initial {
            await handler(priority)
        }
        return observerID
    }

    func removePromotionObserver(_ observerID: UUID) {
        promotionHandlers.removeValue(forKey: observerID)
    }

    func currentPriority() -> Float {
        priority
    }
}

private final class PixivImageRequestWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var continuation: CheckedContinuation<Data, Error>?
    private nonisolated(unsafe) var hasFinished = false
    private nonisolated(unsafe) var pendingResult: Result<Data, Error>?

    nonisolated func install(_ continuation: CheckedContinuation<Data, Error>) -> Bool {
        var pendingResult: Result<Data, Error>?
        lock.lock()
        if hasFinished {
            pendingResult = self.pendingResult
            self.pendingResult = nil
        } else {
            self.continuation = continuation
        }
        lock.unlock()

        if let pendingResult {
            continuation.resume(with: pendingResult)
            return false
        }
        return true
    }

    nonisolated func finish(_ result: Result<Data, Error>) {
        var continuation: CheckedContinuation<Data, Error>?
        lock.lock()
        guard !hasFinished else {
            lock.unlock()
            return
        }
        hasFinished = true
        if let storedContinuation = self.continuation {
            continuation = storedContinuation
            self.continuation = nil
        } else {
            pendingResult = result
        }
        lock.unlock()
        continuation?.resume(with: result)
    }
}

private nonisolated final class PixivImageProgressRelay: Sendable {
    typealias Callback = @Sendable (Int64, Int64?) -> Void
    private struct State {
        var listeners: [UUID: Callback] = [:]
        var latest: (received: Int64, total: Int64?)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let imageKey: String

    init(imageKey: String) {
        self.imageKey = imageKey
    }

    func subscribe(_ id: UUID, callback: Callback?) {
        guard let callback else { return }
        let latest = state.withLock { state in
            state.listeners[id] = callback
            return state.latest
        }
        if let latest {
            callback(latest.received, latest.total)
        }
    }

    func unsubscribe(_ id: UUID) {
        state.withLock { $0.listeners[id] = nil }
    }

    func report(_ received: Int64, total: Int64?) {
        let update = state.withLock { state in
            let previous = state.latest
            let knownTotal = total.flatMap { $0 > 0 ? $0 : nil } ?? previous?.total
            let bytes = previous?.total == knownTotal ? max(received, previous?.received ?? 0) : received
            state.latest = (bytes, knownTotal)
            return (bytes: bytes, total: knownTotal, listeners: state.listeners, first: previous == nil)
        }
        if update.first {
            AppLog.network.debug(
                "image provider progress imageKey=\(imageKey, privacy: .public) receivedBytes=\(update.bytes) totalBytes=\(update.total.map(String.init) ?? "unknown") listeners=\(update.listeners.count)"
            )
        }
        for callback in update.listeners.values {
            callback(update.bytes, update.total)
        }
    }
}

private actor PixivImageRequestCoordinator {
    static let shared = PixivImageRequestCoordinator()

    private struct Entry {
        let id: UUID
        let task: Task<Data, Error>
        let priorityState: PixivImageRequestPriorityState
        var priority: Float
        var waiterCount: Int
        let graceMilliseconds: Int64
        var cancellationGraceTask: Task<Void, Never>?
        let progress: PixivImageProgressRelay
    }

    private var entries: [String: Entry] = [:]

    func promote(key: String, to priority: Float) async {
        guard let entry = entries[key], priority > entry.priority else { return }
        entries[key]?.priority = priority
        await entry.priorityState.promote(to: priority)
    }

    func data(
        for key: String,
        imageKey: String,
        priority: Float,
        graceMilliseconds: Int64,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil,
        operation: @escaping @Sendable (
            PixivImageRequestPriorityState,
            @escaping @Sendable (Int64, Int64?) -> Void
        ) async throws -> Data
    ) async throws -> Data {
        let waiterID = UUID()
        let entry: Entry
        if var existing = entries[key] {
            let existingPriority = existing.priority
            let reusedCancellationGrace = existing.waiterCount == 0 && existing.cancellationGraceTask != nil
            existing.cancellationGraceTask?.cancel()
            existing.cancellationGraceTask = nil
            existing.waiterCount += 1
            existing.progress.subscribe(waiterID, callback: onProgress)
            existing.priority = max(priority, existing.priority)
            entries[key] = existing
            if priority > existingPriority {
                await existing.priorityState.promote(to: priority)
                AppLog.network.info(
                    "image request promoted imageKey=\(imageKey, privacy: .public) from=\(PixivImageRequestLogContext.role(for: existingPriority), privacy: .public) to=\(PixivImageRequestLogContext.role(for: priority), privacy: .public)"
                )
            }
            if reusedCancellationGrace {
                AppLog.network.info(
                    "image request cancellation grace reused imageKey=\(imageKey, privacy: .public) graceMs=\(existing.graceMilliseconds)"
                )
            }
            AppLog.network.debug(
                "image request coalesced imageKey=\(imageKey, privacy: .public) existingRole=\(PixivImageRequestLogContext.role(for: existingPriority), privacy: .public) requestedRole=\(PixivImageRequestLogContext.role(for: priority), privacy: .public) waiters=\(existing.waiterCount)"
            )
            entry = existing
        } else {
            let priorityState = PixivImageRequestPriorityState(priority: priority)
            let entryID = UUID()
            let progress = PixivImageProgressRelay(imageKey: imageKey)
            progress.subscribe(waiterID, callback: onProgress)
            let task = Task.detached(priority: Self.taskPriority(for: priority)) {
                try await operation(priorityState, progress.report)
            }
            let newEntry = Entry(
                id: entryID,
                task: task,
                priorityState: priorityState,
                priority: priority,
                waiterCount: 1,
                graceMilliseconds: graceMilliseconds,
                cancellationGraceTask: nil,
                progress: progress
            )
            entries[key] = newEntry
            entry = newEntry
        }

        do {
            let data = try await awaitTask(entry.task)
            releaseWaiter(
                key: key,
                imageKey: imageKey,
                entryID: entry.id,
                waiterID: waiterID,
                cancelled: false
            )
            return data
        } catch {
            releaseWaiter(
                key: key,
                imageKey: imageKey,
                entryID: entry.id,
                waiterID: waiterID,
                cancelled: Task.isCancelled
            )
            throw error
        }
    }

    private func awaitTask(_ task: Task<Data, Error>) async throws -> Data {
        let waiter = PixivImageRequestWaiter()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                guard waiter.install(continuation) else { return }
                Task.detached {
                    do {
                        waiter.finish(.success(try await task.value))
                    } catch {
                        waiter.finish(.failure(error))
                    }
                }
            }
        }, onCancel: {
            waiter.finish(.failure(CancellationError()))
        })
    }

    private func releaseWaiter(
        key: String,
        imageKey: String,
        entryID: UUID,
        waiterID: UUID,
        cancelled: Bool
    ) {
        guard var entry = entries[key], entry.id == entryID else { return }
        entry.waiterCount = max(0, entry.waiterCount - 1)
        entry.progress.unsubscribe(waiterID)

        if cancelled, entry.waiterCount > 0 {
            AppLog.network.debug(
                "image request waiter cancelled imageKey=\(imageKey, privacy: .public) remainingWaiters=\(entry.waiterCount)"
            )
        }

        if cancelled, entry.waiterCount == 0 {
            if entry.graceMilliseconds > 0 {
                if entry.cancellationGraceTask == nil {
                    let graceMilliseconds = entry.graceMilliseconds
                    entry.cancellationGraceTask = Task { [weak self] in
                        do {
                            try await Task.sleep(for: .milliseconds(graceMilliseconds))
                        } catch {
                            return
                        }
                        await self?.cancelAfterGrace(
                            key: key,
                            imageKey: imageKey,
                            entryID: entryID
                        )
                    }
                    AppLog.network.info(
                        "image request cancellation grace scheduled imageKey=\(imageKey, privacy: .public) graceMs=\(graceMilliseconds)"
                    )
                }
            } else {
                entry.task.cancel()
                AppLog.network.debug(
                    "image request coalesced task cancelled imageKey=\(imageKey, privacy: .public) remainingWaiters=0"
                )
            }
        }

        if entry.waiterCount == 0, entry.cancellationGraceTask == nil {
            entries.removeValue(forKey: key)
        } else {
            entries[key] = entry
        }
    }

    private func cancelAfterGrace(key: String, imageKey: String, entryID: UUID) {
        guard !Task.isCancelled, let entry = entries[key],
              entry.id == entryID,
              entry.waiterCount == 0 else {
            return
        }
        entry.task.cancel()
        entries.removeValue(forKey: key)
        AppLog.network.info(
            "image request cancellation grace expired imageKey=\(imageKey, privacy: .public) graceMs=\(entry.graceMilliseconds)"
        )
    }

    private static func taskPriority(for priority: Float) -> TaskPriority {
        if priority <= ImageRequestPriority.background {
            return .background
        }
        if priority >= ImageRequestPriority.visible {
            return .userInitiated
        }
        return .utility
    }
}

final class DirectImageDataProvider: ImageDataProvider {
    let url: URL
    let cacheKey: String
    let priority: Float
    let usesSegmentedDownload: Bool
    let onProgress: (@Sendable (Int64, Int64?) -> Void)?

    init(
        url: URL,
        cacheKey: String? = nil,
        priority: Float = URLSessionTask.defaultPriority,
        usesSegmentedDownload: Bool = false,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) {
        self.url = url
        self.cacheKey = cacheKey ?? url.absoluteString
        self.priority = priority
        self.usesSegmentedDownload = usesSegmentedDownload
        self.onProgress = onProgress
    }

    var contentURL: URL? {
        url
    }

    static func promote(url: URL, to priority: Float) async {
        await PixivImageRequestCoordinator.shared.promote(key: url.absoluteString, to: priority)
    }

    func data() async throws -> Data {
        let url = self.url
        let cacheKey = self.cacheKey
        let headers = Self.requestHeaders(for: url)
        let priority = self.priority
        let usesSegmentedDownload = self.usesSegmentedDownload
        let onProgress = self.onProgress
        let imageKey = PixivImageRequestLogContext.key(for: url)
        let requestRole = PixivImageRequestLogContext.role(for: priority)
        let graceMilliseconds: Int64 = switch (usesSegmentedDownload, requestRole) {
        case (true, "prefetch"): 400
        case (true, "visible"): 50
        default: 0
        }

        return try await PixivImageRequestCoordinator.shared.data(
            for: cacheKey,
            imageKey: imageKey,
            priority: priority,
            graceMilliseconds: graceMilliseconds,
            onProgress: onProgress
        ) { priorityState, reportProgress in
            try await Self.downloadImageData(
                from: url,
                headers: headers,
                priorityState: priorityState,
                usesSegmentedDownload: usesSegmentedDownload,
                cancellationGraceMilliseconds: graceMilliseconds,
                onProgress: reportProgress
            )
        }
    }

    private static func requestHeaders(for url: URL) -> [String: String] {
        let request = URLRequest(url: url)
        return PixivImageLoader.shared.modified(for: request)?.allHTTPHeaderFields ?? [:]
    }

    private static func downloadImageData(
        from url: URL,
        headers: [String: String],
        priorityState: PixivImageRequestPriorityState,
        usesSegmentedDownload: Bool,
        cancellationGraceMilliseconds: Int64,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> Data {
        let requestID = String(UUID().uuidString.prefix(8))
        guard let host = url.host else {
            throw KingfisherError.imageSettingError(reason: .emptySource)
        }

        guard PixivNetworkConfiguration.isPixivImageHost(host) else {
            throw KingfisherError.imageSettingError(reason: .emptySource)
        }

        let priority = await priorityState.currentPriority()
        try Task.checkCancellation()
        let requestKind = PixivImageRequestLogContext.kind(for: url)
        let requestRole = PixivImageRequestLogContext.role(for: priority)
        let imageKey = PixivImageRequestLogContext.key(for: url)
        let domain = PixivImageDomain.selected.rawValue
        let routedHost = PixivNetworkConfiguration.routedImageURL(from: url).host ?? host
        let configuredConcurrency: Int?
        if usesSegmentedDownload {
            configuredConcurrency = await MainActor.run {
                UserSettingStore.shared.userSetting.downloadConcurrency
            }
        } else {
            configuredConcurrency = nil
        }
        let queuedAt = DispatchTime.now().uptimeNanoseconds
        AppLog.network.debug(
            "image request queued id=\(requestID, privacy: .public) imageKey=\(imageKey, privacy: .public) kind=\(requestKind, privacy: .public) role=\(requestRole, privacy: .public) domain=\(domain, privacy: .public) host=\(host, privacy: .public) routedHost=\(routedHost, privacy: .public) segmented=\(usesSegmentedDownload) configuredConcurrency=\(configuredConcurrency.map(String.init) ?? "1") priority=\(priority) cancellationGraceMs=\(cancellationGraceMilliseconds)"
        )

        let data: Data
        var activeAfter: Int?
        var networkStartedAt = queuedAt
        if requestRole == "background" || requestRole == "prefetch" {
            await PixivVisibleImageActivity.shared.waitUntilIdle(unlessVisible: priorityState)
        }
        let activePriority = await priorityState.currentPriority()
        let tracksVisibleActivity = activePriority >= ImageRequestPriority.visible
        if tracksVisibleActivity { await PixivVisibleImageActivity.shared.begin() }

        if usesSegmentedDownload {
            do {
                let deadline = PixivRequestDeadline(timeoutInterval: 300)
                data = try await NetworkClient.shared.concurrentDownloadData(
                    from: url,
                    headers: headers,
                    concurrency: configuredConcurrency ?? 1,
                    priorityState: priorityState,
                    onProgress: onProgress,
                    deadline: deadline
                )
                if tracksVisibleActivity {
                    await PixivVisibleImageActivity.shared.end()
                }
            } catch {
                if tracksVisibleActivity {
                    await PixivVisibleImageActivity.shared.end()
                }
                let durationMs = (DispatchTime.now().uptimeNanoseconds - queuedAt) / 1_000_000
                let outcome = PixivImageRequestLogContext.isCancellation(error) ? "cancelled" : "failed"
                AppLog.network.error(
                    "image request \(outcome, privacy: .public) id=\(requestID, privacy: .public) imageKey=\(imageKey, privacy: .public) kind=\(requestKind, privacy: .public) role=\(requestRole, privacy: .public) segmented=true durationMs=\(durationMs) error=\(error.localizedDescription, privacy: .public)"
                )
                throw error
            }
        } else {
            let admissionID = UUID()
            await priorityState.observePromotions(after: activePriority) { effectivePriority in
                await PixivImageRequestLimiter.shared.promote(
                    requestID: admissionID,
                    to: effectivePriority
                )
            }
            let admittedPriority = await priorityState.currentPriority()
            guard let activeCount = await PixivImageRequestLimiter.shared.acquireWithCount(
                priority: admittedPriority,
                requestID: admissionID
            ) else {
                if tracksVisibleActivity { await PixivVisibleImageActivity.shared.end() }
                throw CancellationError()
            }
            guard !Task.isCancelled else {
                await PixivImageRequestLimiter.shared.release()
                if tracksVisibleActivity { await PixivVisibleImageActivity.shared.end() }
                throw CancellationError()
            }
            networkStartedAt = DispatchTime.now().uptimeNanoseconds
            let queueWaitMs = (networkStartedAt - queuedAt) / 1_000_000
            let capacityClass = requestRole == "visible" ? "visible" : "shared"
            AppLog.network.debug(
                "image request started id=\(requestID, privacy: .public) imageKey=\(imageKey, privacy: .public) kind=\(requestKind, privacy: .public) role=\(requestRole, privacy: .public) active=\(activeCount)/16 capacityClass=\(capacityClass, privacy: .public) visibleReserve=\(PixivImageRequestLimiter.visibleReservation) queueWaitMs=\(queueWaitMs)"
            )
            do {
                data = try await NetworkClient.shared.fetchImageData(
                    from: url,
                    headers: headers,
                    onProgress: onProgress
                )
                activeAfter = await PixivImageRequestLimiter.shared.releaseWithCount()
                if tracksVisibleActivity {
                    await PixivVisibleImageActivity.shared.end()
                }
            } catch {
                activeAfter = await PixivImageRequestLimiter.shared.releaseWithCount()
                if tracksVisibleActivity {
                    await PixivVisibleImageActivity.shared.end()
                }
                let durationMs = (DispatchTime.now().uptimeNanoseconds - networkStartedAt) / 1_000_000
                let outcome = PixivImageRequestLogContext.isCancellation(error) ? "cancelled" : "failed"
                AppLog.network.error(
                    "image request \(outcome, privacy: .public) id=\(requestID, privacy: .public) imageKey=\(imageKey, privacy: .public) kind=\(requestKind, privacy: .public) role=\(requestRole, privacy: .public) segmented=false durationMs=\(durationMs) activeAfter=\(activeAfter ?? 0) error=\(error.localizedDescription, privacy: .public)"
                )
                throw error
            }
        }

        let completedAt = DispatchTime.now().uptimeNanoseconds
        let totalDurationMs = (completedAt - queuedAt) / 1_000_000
        let networkDurationMs = (completedAt - networkStartedAt) / 1_000_000
        AppLog.network.info(
            "image request completed id=\(requestID, privacy: .public) imageKey=\(imageKey, privacy: .public) kind=\(requestKind, privacy: .public) role=\(requestRole, privacy: .public) domain=\(domain, privacy: .public) segmented=\(usesSegmentedDownload) bytes=\(data.count) totalDurationMs=\(totalDurationMs) networkDurationMs=\(networkDurationMs) activeAfter=\(activeAfter.map(String.init) ?? "child")"
        )
        return data
    }

}

extension ImageDataProvider where Self == DirectImageDataProvider {
    static func direct(
        _ url: URL,
        cacheKey: String? = nil,
        priority: Float = URLSessionTask.defaultPriority,
        usesSegmentedDownload: Bool = false
    ) -> DirectImageDataProvider {
        DirectImageDataProvider(
            url: url,
            cacheKey: cacheKey,
            priority: priority,
            usesSegmentedDownload: usesSegmentedDownload
        )
    }
}

extension Source {
    nonisolated static func pixivNetwork(
        _ url: URL,
        cacheKey: String? = nil,
        priority: Float = URLSessionTask.defaultPriority,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) -> Source {
        guard let host = url.host,
              PixivNetworkConfiguration.isPixivImageHost(host) else {
            return .network(KF.ImageResource(downloadURL: url, cacheKey: cacheKey))
        }
        let usesSegmentedDownload = PixivNetworkConfiguration.isOriginalImageURL(url)
        guard usesSegmentedDownload || PixivNetworkConfiguration.isDirectMode else {
            return .network(KF.ImageResource(downloadURL: url, cacheKey: cacheKey))
        }
        return .provider(
            DirectImageDataProvider(
                url: url,
                cacheKey: cacheKey,
                priority: priority,
                usesSegmentedDownload: usesSegmentedDownload,
                onProgress: onProgress
            )
        )
    }

    nonisolated static func directNetwork(
        _ url: URL,
        cacheKey: String? = nil,
        priority: Float = URLSessionTask.defaultPriority
    ) -> Source {
        .pixivNetwork(url, cacheKey: cacheKey, priority: priority)
    }
}
