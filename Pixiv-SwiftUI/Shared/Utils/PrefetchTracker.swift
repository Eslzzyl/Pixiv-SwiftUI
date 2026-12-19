import Foundation
import Kingfisher
import os.log

enum ImagePrefetchScope: Hashable, Sendable {
    case feed
    case detail
}

struct ImageRequestResult {
    let image: KFCrossPlatformImage
    let cacheType: String
}

@MainActor
final class ImageRequestCoordinator {
    static let shared = ImageRequestCoordinator()

    private struct Entry {
        let id: UUID
        let task: Task<ImageRequestResult, Error>
        var waiterIDs: Set<UUID>
        var progressCallbacks: [UUID: @MainActor @Sendable (Double?) -> Void]
        var latestProgress: Double?
        var hasReportedProgress: Bool
        var hasLoggedProgress: Bool
    }

    private var entries: [String: Entry] = [:]

    private init() {}

    func retrieve(
        key: String,
        operation: @escaping @Sendable (@escaping @Sendable (Double?) -> Void) async throws -> ImageRequestResult,
        onProgress: (@MainActor @Sendable (Double?) -> Void)? = nil
    ) async throws -> ImageRequestResult {
        let waiterID = UUID()
        let entry: Entry

        if var existingEntry = entries[key] {
            existingEntry.waiterIDs.insert(waiterID)
            if let onProgress {
                existingEntry.progressCallbacks[waiterID] = onProgress
            }
            entries[key] = existingEntry
            AppLog.network.debug(
                "image progress waiter joined request=\(String(existingEntry.id.uuidString.prefix(8)), privacy: .public) waiters=\(existingEntry.waiterIDs.count) listeners=\(existingEntry.progressCallbacks.count) latest=\(existingEntry.hasReportedProgress)"
            )
            entry = existingEntry
            if existingEntry.hasReportedProgress {
                onProgress?(existingEntry.latestProgress)
            }
        } else {
            let requestID = UUID()
            let task = Task { [weak self] in
                try await operation { progress in
                    Task { @MainActor in
                        self?.reportProgress(key: key, requestID: requestID, progress: progress)
                    }
                }
            }
            let callbacks = onProgress.map { [waiterID: $0] } ?? [:]
            let newEntry = Entry(
                id: requestID,
                task: task,
                waiterIDs: [waiterID],
                progressCallbacks: callbacks,
                latestProgress: nil,
                hasReportedProgress: false,
                hasLoggedProgress: false
            )
            entries[key] = newEntry
            AppLog.network.debug(
                "image progress request started request=\(String(requestID.uuidString.prefix(8)), privacy: .public) listeners=\(callbacks.count)"
            )
            entry = newEntry
        }

        return try await withTaskCancellationHandler(operation: {
            defer {
                release(key: key, requestID: entry.id, waiterID: waiterID)
            }
            return try await entry.task.value
        }, onCancel: {
            Task { @MainActor [weak self] in
                self?.release(key: key, requestID: entry.id, waiterID: waiterID)
            }
        })
    }

    private func reportProgress(key: String, requestID: UUID, progress: Double?) {
        guard var entry = entries[key], entry.id == requestID else { return }
        if let previous = entry.latestProgress {
            guard let progress, progress > previous else { return }
        }
        entry.latestProgress = progress
        entry.hasReportedProgress = true
        let shouldLog = !entry.hasLoggedProgress
        entry.hasLoggedProgress = true
        entries[key] = entry
        if shouldLog {
            let fraction = progress.map { String(format: "%.3f", $0) } ?? "unknown"
            AppLog.network.debug(
                "image progress delivered request=\(String(requestID.uuidString.prefix(8)), privacy: .public) fraction=\(fraction, privacy: .public) listeners=\(entry.progressCallbacks.count) waiters=\(entry.waiterIDs.count)"
            )
        }
        for callback in entry.progressCallbacks.values {
            callback(progress)
        }
    }

    private func release(key: String, requestID: UUID, waiterID: UUID) {
        guard var entry = entries[key],
              entry.id == requestID,
              entry.waiterIDs.remove(waiterID) != nil
        else {
            return
        }

        entry.progressCallbacks.removeValue(forKey: waiterID)
        if entry.waiterIDs.isEmpty {
            entries.removeValue(forKey: key)
            entry.task.cancel()
        } else {
            entries[key] = entry
        }
    }
}

actor ImageCacheLookup {
    static let shared = ImageCacheLookup()

    func firstCachedURL(targetURL: String, fallbackURLs: [String]) -> String? {
        var seenURLs = Set<String>()

        for url in [targetURL] + fallbackURLs {
            guard !url.isEmpty,
                  let validURL = URL(string: url),
                  seenURLs.insert(url).inserted,
                  ImageCache.default.isCached(forKey: validURL.absoluteString) else {
                continue
            }
            return url
        }

        return nil
    }
}

enum ImageRequestKey {
    static func make(
        source: Kingfisher.Source,
        processorIdentifier: String?,
        targetCache: ImageCache?,
        expiration: TimeInterval
    ) -> String {
        let cacheIdentifier = targetCache.map { String(describing: ObjectIdentifier($0)) } ?? "default"
        return [
            source.cacheKey,
            processorIdentifier ?? "original",
            cacheIdentifier,
            String(expiration)
        ].joined(separator: "\u{1F}")
    }
}

enum ImageRequestPriority {
    nonisolated static let background = URLSessionTask.lowPriority
    nonisolated static let prefetch = (URLSessionTask.lowPriority + URLSessionTask.defaultPriority) / 2
    nonisolated static let visible = URLSessionTask.highPriority
}

actor PixivVisibleImageActivity {
    static let shared = PixivVisibleImageActivity()

    private var activeCount = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var queuedImages: [ObjectIdentifier: CheckedContinuation<Void, Never>] = [:]

    func begin() {
        activeCount += 1
    }

    func end() {
        activeCount = max(0, activeCount - 1)
        guard activeCount == 0, !idleWaiters.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        waiters.forEach { $0.resume() }
        let images = queuedImages.values
        queuedImages.removeAll()
        images.forEach { $0.resume() }
    }

    func waitUntilIdle(unlessVisible state: PixivImageRequestPriorityState) async {
        guard activeCount > 0 else { return }
        await withCheckedContinuation { continuation in
            queuedImages[ObjectIdentifier(state)] = continuation
            Task {
                if await state.currentPriority() >= ImageRequestPriority.visible { resumeImage(state) }
            }
        }
    }

    func resumeImage(_ state: PixivImageRequestPriorityState) {
        queuedImages.removeValue(forKey: ObjectIdentifier(state))?.resume()
    }

    func waitUntilIdle() async {
        guard activeCount > 0 else { return }
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }
}

/// 预取进度追踪器（引用类型，避免 @State 触发不必要的视图重绘）
@MainActor
public final class PrefetchTracker {
    public var nextPrefetchIndex: Int = 0

    public init() {}
}

@MainActor
final class ImagePrefetchCoordinator {
    static let shared = ImagePrefetchCoordinator()

    private struct PendingSource {
        let source: Kingfisher.Source
        let order: UInt64
        var priority: Float
        var scopes: Set<ImagePrefetchScope>
    }

    private var activePrefetcher: ImagePrefetcher?
    private var pendingSources: [PendingSource] = []
    private var activeKeys = Set<String>()
    private var activeBatchKeys = Set<String>()
    private var activeBatchSources: [PendingSource] = []
    private var activeScope: ImagePrefetchScope?
    private var nextOrder: UInt64 = 0
    private var generation: UInt = 0
    private var scheduledStartTask: Task<Void, Never>?
    private let maxConcurrentDownloads = 2
    private let maxPendingSources = 12

    private init() {}

    func enqueue(
        sources: [Kingfisher.Source],
        priority: Float = ImageRequestPriority.background,
        scope: ImagePrefetchScope = .feed
    ) {
        let clampedPriority = min(max(priority, URLSessionTask.lowPriority), URLSessionTask.highPriority)
        var addedCount = 0
        var cachedCount = 0

        for source in sources {
            let cacheKey = source.cacheKey
            if let index = pendingSources.firstIndex(where: { $0.source.cacheKey == cacheKey }) {
                if ImageCache.default.isCached(forKey: cacheKey) {
                    pendingSources.remove(at: index)
                    cachedCount += 1
                } else {
                    pendingSources[index].scopes.insert(scope)
                    if clampedPriority > pendingSources[index].priority {
                        pendingSources[index].priority = clampedPriority
                    }
                }
                continue
            }

            guard !activeKeys.contains(cacheKey) else { continue }
            guard !ImageCache.default.isCached(forKey: cacheKey) else {
                cachedCount += 1
                continue
            }

            pendingSources.append(
                PendingSource(
                    source: source,
                    order: nextOrder,
                    priority: clampedPriority,
                    scopes: [scope]
                )
            )
            addedCount += 1
            nextOrder &+= 1
        }

        pendingSources.sort { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority > rhs.priority
            }
            return lhs.order < rhs.order
        }
        let prunedCount = prunePendingSourcesIfNeeded()
        if prunedCount > 0 {
            AppLog.network.info(
                "image prefetch pruned count=\(prunedCount) pending=\(self.pendingSources.count) reason=pendingLimit"
            )
        }
        let pendingCountAfterEnqueue = pendingSources.count
        let activePrefetcherCount = activePrefetcher == nil ? 0 : 1
        let requestRole = PixivImageRequestLogContext.role(for: clampedPriority)
        AppLog.network.debug(
            "image prefetch enqueue requested=\(sources.count) added=\(addedCount) cached=\(cachedCount) pruned=\(prunedCount) role=\(requestRole, privacy: .public) priority=\(clampedPriority) pending=\(pendingCountAfterEnqueue) active=\(activePrefetcherCount)"
        )
        startNextBatchIfNeeded()
    }

    private func prunePendingSourcesIfNeeded() -> Int {
        guard pendingSources.count > maxPendingSources else { return 0 }

        let retainedKeys = Set(
            pendingSources
                .sorted {
                    if $0.priority != $1.priority {
                        return $0.priority > $1.priority
                    }
                    return $0.order > $1.order
                }
                .prefix(maxPendingSources)
                .map { $0.source.cacheKey }
        )
        let prunedCount = pendingSources.count - retainedKeys.count
        pendingSources.removeAll { !retainedKeys.contains($0.source.cacheKey) }
        return prunedCount
    }

    func removePending(cacheKey: String) {
        let pendingCount = pendingSources.count
        pendingSources.removeAll { $0.source.cacheKey == cacheKey }
        let removedCount = pendingCount - pendingSources.count
        if removedCount > 0 {
            let pendingCountAfterRemoval = pendingSources.count
            AppLog.network.debug(
                "image prefetch removed count=\(removedCount) pending=\(pendingCountAfterRemoval)"
            )
        }
        if pendingSources.isEmpty {
            scheduledStartTask?.cancel()
            scheduledStartTask = nil
        }
        startNextBatchIfNeeded()
    }

    func cancelPending(scope: ImagePrefetchScope) {
        let pendingCount = pendingSources.count
        var changedCount = 0
        for index in pendingSources.indices.reversed() {
            guard pendingSources[index].scopes.remove(scope) != nil else { continue }
            changedCount += 1
            if pendingSources[index].scopes.isEmpty {
                pendingSources.remove(at: index)
            }
        }

        if activeScope == scope {
            generation &+= 1
            activePrefetcher?.stop()
            activePrefetcher = nil
            activeKeys.subtract(activeBatchKeys)
            activeBatchKeys.removeAll()
            activeScope = nil

            for source in activeBatchSources {
                var retainedSource = source
                retainedSource.scopes.remove(scope)
                if !retainedSource.scopes.isEmpty {
                    pendingSources.append(retainedSource)
                }
            }
            activeBatchSources.removeAll()
        }

        if changedCount > 0 || pendingCount != pendingSources.count {
            AppLog.network.debug(
                "image prefetch cancelled count=\(changedCount) scope=\(String(describing: scope)) pending=\(self.pendingSources.count)"
            )
        }
        if pendingSources.isEmpty {
            scheduledStartTask?.cancel()
            scheduledStartTask = nil
        }
        startNextBatchIfNeeded()
    }

    func stop() {
        let pendingCount = pendingSources.count
        let hadActivePrefetcher = activePrefetcher != nil
        generation &+= 1
        scheduledStartTask?.cancel()
        scheduledStartTask = nil
        activePrefetcher?.stop()
        activePrefetcher = nil
        pendingSources.removeAll()
        activeKeys.removeAll()
        activeBatchKeys.removeAll()
        activeBatchSources.removeAll()
        activeScope = nil
        if pendingCount > 0 || hadActivePrefetcher {
            AppLog.network.debug(
                "image prefetch stopped pending=\(pendingCount) active=\(hadActivePrefetcher ? 1 : 0)"
            )
        }
    }

    private func startNextBatchIfNeeded() {
        guard activePrefetcher == nil, !pendingSources.isEmpty else { return }
        guard scheduledStartTask == nil else { return }

        let currentGeneration = generation
        let delay = Duration.milliseconds(200)
        let pendingCount = pendingSources.count
        AppLog.network.debug(
            "image prefetch waiting for idle start delayMs=200 pending=\(pendingCount)"
        )
        scheduledStartTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }

            guard let self, self.generation == currentGeneration else { return }
            let visibleWaitStartedAt = DispatchTime.now().uptimeNanoseconds
            await PixivVisibleImageActivity.shared.waitUntilIdle()
            let visibleWaitMs = (DispatchTime.now().uptimeNanoseconds - visibleWaitStartedAt) / 1_000_000
            guard !Task.isCancelled, self.generation == currentGeneration else { return }
            self.scheduledStartTask = nil
            self.startNextBatch(visibleWaitMs: visibleWaitMs)
        }
    }

    private func startNextBatch(visibleWaitMs: UInt64) {
        guard activePrefetcher == nil, !pendingSources.isEmpty else { return }

        let batchPriority = pendingSources[0].priority
        let batchScope = pendingSources[0].scopes.contains(.detail) ? ImagePrefetchScope.detail : .feed
        let batchRole = PixivImageRequestLogContext.role(for: batchPriority)
        var selectedCount = 0
        for pendingSource in pendingSources {
            guard pendingSource.priority == batchPriority,
                  pendingSource.scopes.contains(batchScope),
                  selectedCount < maxConcurrentDownloads else { break }
            selectedCount += 1
        }
        let batch = Array(pendingSources.prefix(selectedCount))
        let batchCount = batch.count
        pendingSources.removeFirst(batchCount)
        let batchKeys = Set(batch.map { $0.source.cacheKey })
        activeKeys.formUnion(batchKeys)
        activeBatchKeys = batchKeys
        activeBatchSources = batch
        activeScope = batchScope
        let currentGeneration = generation
        let pendingCountAfterStart = pendingSources.count
        let concurrency = maxConcurrentDownloads
        AppLog.network.info(
            "image prefetch batch started count=\(batchCount) role=\(batchRole, privacy: .public) priority=\(batchPriority) pending=\(pendingCountAfterStart) concurrency=\(concurrency) idleDelayMs=200 visibleWaitMs=\(visibleWaitMs)"
        )

        var sourceSerializer = DefaultCacheSerializer()
        sourceSerializer.preferCacheOriginalData = true
        let prefetcher = ImagePrefetcher(
            sources: batch.map(\.source),
            options: [
                .requestModifier(PixivImageLoader.shared),
                .cacheOriginalImage,
                .cacheSerializer(sourceSerializer),
                .downloadPriority(batchPriority),
            ],
            completionHandler: { [weak self] skippedResources, failedResources, completedResources in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == currentGeneration else { return }
                    self.activePrefetcher = nil
                    self.activeKeys.subtract(batchKeys)
                    self.activeBatchKeys.removeAll()
                    self.activeBatchSources.removeAll()
                    self.activeScope = nil
                    AppLog.network.info(
                        "image prefetch batch completed count=\(batchCount) role=\(batchRole, privacy: .public) completed=\(completedResources.count) failed=\(failedResources.count) skipped=\(skippedResources.count) pending=\(self.pendingSources.count)"
                    )
                    self.startNextBatchIfNeeded()
                }
            }
        )
        prefetcher.maxConcurrentDownloads = maxConcurrentDownloads
        activePrefetcher = prefetcher
        prefetcher.start()
    }
}
