import Foundation
import os

@MainActor
final class UgoiraResourceLoader {
    static let shared = UgoiraResourceLoader()
    nonisolated static let cacheRoot = URL.cachesDirectory.appending(
        path: "UgoiraFrames",
        directoryHint: .isDirectory
    )

    struct Resource {
        let metadata: UgoiraMetadata
        let frames: [URL]
    }

    private struct Key: Hashable {
        let illustId: Int
        let quality: Int
        let accountGeneration: UInt
    }

    private struct Subscriber {
        let wantsDownload: () -> Bool
        let onStatus: (UgoiraStatus) -> Void
        let continuation: CheckedContinuation<Resource, Error>
    }

    @MainActor
    private final class Transfer {
        var subscribers: [UUID: Subscriber] = [:]
        var task: Task<Void, Never>?
        var refresh = false
        var status: UgoiraStatus = .idle

        func update(_ value: UgoiraStatus) {
            guard status != value else { return }
            status = value
            for subscriber in subscribers.values { subscriber.onStatus(value) }
        }

        func report(_ received: Int64, total: Int64?) {
            guard case .downloading(let previous, let expected) = status,
                  received >= previous else { return }
            update(.downloading(receivedBytes: received, totalBytes: total ?? expected))
        }
    }

    private var transfers: [Key: Transfer] = [:]

    private let stores = NSHashTable<UgoiraStore>.weakObjects()
    private var clearing: Task<Void, Error>?
    private var exports = 0
    private var exportWaiters: [CheckedContinuation<Void, Never>] = []

    func register(_ store: UgoiraStore) {
        stores.add(store)
    }

    func beginExport() {
        exports += 1
    }

    func endExport() {
        exports -= 1
        if exports == 0 {
            for waiter in exportWaiters { waiter.resume() }
            exportWaiters.removeAll()
        }
    }

    func clearCache() async throws {
        while exports > 0 {
            await withCheckedContinuation { exportWaiters.append($0) }
        }
        if let clearing { return try await clearing.value }
        for store in stores.allObjects { store.resetForCacheClear() }
        UgoiraFrameCache.shared.removeAll()
        let tasks = transfers.values.compactMap(\.task)
        for task in tasks { task.cancel() }
        let removal = Task {
            for task in tasks { await task.value }
            try await UgoiraFrameArchive.removeCache(at: Self.cacheRoot)
        }
        clearing = removal
        defer { clearing = nil }
        try await removal.value
    }

    func load(
        illustId: Int,
        quality: Int,
        metadata: UgoiraMetadata? = nil,
        refresh: Bool = false,
        wantsDownload: @escaping () -> Bool,
        onStatus: @escaping (UgoiraStatus) -> Void
    ) async throws -> Resource {
        if let clearing { _ = await clearing.result }
        let key = Key(illustId: illustId, quality: quality, accountGeneration: AccountStore.shared.accountGeneration)
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let transfer = transfers[key] ?? Transfer()
                transfer.refresh = transfer.refresh || refresh
                transfer.subscribers[id] = Subscriber(
                    wantsDownload: wantsDownload,
                    onStatus: onStatus,
                    continuation: continuation
                )
                if transfer.task != nil {
                    onStatus(transfer.status)
                    return
                }
                transfers[key] = transfer
                transfer.task = Task {
                    let result: Result<Resource, Error>
                    do {
                        let resource = try await LogContext.withContext(["ugoira": String(illustId)]) {
                            try await self.resolve(key, transfer: transfer, metadata: metadata)
                        }
                        result = .success(resource)
                    } catch {
                        result = .failure(error)
                    }
                    guard transfers[key] === transfer else { return }
                    transfers[key] = nil
                    for subscriber in transfer.subscribers.values {
                        subscriber.continuation.resume(with: result)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in self.unsubscribe(id, from: key) }
        }
    }

    private func unsubscribe(_ id: UUID, from key: Key) {
        guard let transfer = transfers[key], let subscriber = transfer.subscribers.removeValue(forKey: id) else { return }
        subscriber.continuation.resume(throwing: CancellationError())
        if transfer.subscribers.isEmpty {
            transfers[key] = nil
            transfer.task?.cancel()
        }
    }

    private func resolve(_ key: Key, transfer: Transfer, metadata: UgoiraMetadata?) async throws -> Resource {
        try Task.checkCancellation()
        let info: UgoiraMetadata
        if let metadata {
            info = metadata
        } else {
            AppLog.ugoira.debug("加载动图元数据 illustId=\(key.illustId, privacy: .public)")
            info = try await PixivAPI.shared.illustAPI.getUgoiraMetadata(illustId: key.illustId).ugoiraMetadata
        }
        try Task.checkCancellation()
        let names = info.frames.map(\.file)
        let directory = Self.cacheRoot.appendingPathComponent(
            "\(key.illustId)_\(key.quality)",
            isDirectory: true
        )
        if !transfer.refresh,
           let frames = try await UgoiraFrameArchive.cached(in: directory, names: names),
           !transfer.refresh {
            AppLog.ugoira.debug("动图帧缓存命中 frames.count=\(frames.count)")
            return Resource(metadata: info, frames: frames)
        }
        try Task.checkCancellation()
        guard transfer.subscribers.values.contains(where: { $0.wantsDownload() }) else {
            return Resource(metadata: info, frames: [])
        }
        let address = info.zipUrls.url(for: key.quality)
        guard let url = URL(string: address) else { throw UgoiraError.invalidURL }
        let headers = PixivImageLoader.shared.modified(for: URLRequest(url: url))?.allHTTPHeaderFields ?? [:]
        let progress = UgoiraProgressThrottle()
        transfer.update(.downloading(receivedBytes: 0, totalBytes: nil))
        AppLog.ugoira.debug("开始下载动图 quality=\(key.quality)，frames.count=\(names.count)")
        let (zip, response) = try await NetworkClient.shared.concurrentDownload(
            from: url,
            headers: headers,
            concurrency: UserSettingStore.shared.userSetting.downloadConcurrency
        ) { received, total in
            guard progress.shouldReport(received, total: total) else { return }
            Task { @MainActor in transfer.report(received, total: total) }
        }
        defer { try? FileManager.default.removeItem(at: zip) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw UgoiraError.downloadFailed
        }
        if let size = try zip.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            transfer.report(Int64(size), total: Int64(size))
        }
        transfer.update(.unzipping)
        AppLog.ugoira.debug("下载完成，开始解压")
        let frames = try await UgoiraFrameArchive.extract(zip: zip, into: directory, names: names)
        AppLog.ugoira.info("解压并缓存完成，frameURLs.count=\(frames.count)")
        return Resource(metadata: info, frames: frames)
    }
}

nonisolated final class UgoiraProgressThrottle: Sendable {
    private struct State {
        var lastBytes: Int64 = -1
        var nextUpdate: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func shouldReport(_ received: Int64, total: Int64?, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        state.withLock { state in
            guard received > state.lastBytes,
                  now >= state.nextUpdate || total == received else { return false }
            state.lastBytes = received
            state.nextUpdate = now + 125_000_000
            return true
        }
    }
}
