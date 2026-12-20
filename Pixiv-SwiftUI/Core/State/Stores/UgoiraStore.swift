import Foundation
import Observation
import os.log

enum UgoiraStatus: Equatable {
    case idle
    case downloading(receivedBytes: Int64, totalBytes: Int64?)
    case unzipping
    case ready
    case error(String)
}

@MainActor
@Observable
final class UgoiraStore {
    let illustId: Int
    let expiration: CacheExpiration

    private(set) var status: UgoiraStatus = .idle
    private(set) var frameURLs: [URL] = []
    private(set) var frameDelays: [TimeInterval] = []

    private let quality: Int
    @ObservationIgnored private var metadata: UgoiraMetadata?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var downloadRequested = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var needsFreshFrames = false
    @ObservationIgnored private var retriedDecode = false

    init(illustId: Int, expiration: CacheExpiration = .hours(1)) {
        self.illustId = illustId
        self.expiration = expiration
        self.quality = UserSettingStore.shared.userSetting.downloadQuality
        UgoiraResourceLoader.shared.register(self)
    }

    var isReady: Bool { !frameURLs.isEmpty }

    func loadIfNeeded() async {
        guard status == .idle, !Task.isCancelled else { return }
        requestLoad(download: UserSettingStore.shared.userSetting.autoPlayUgoira)
        await downloadTask?.value
    }

    func startDownload() {
        if case .error = status { retriedDecode = false }
        requestLoad(download: true)
    }

    func recoverFromDecodeFailure() {
        guard isReady else { return }
        frameURLs = []
        needsFreshFrames = true
        guard !retriedDecode else {
            status = .error(UgoiraError.frameNotFound.localizedDescription)
            return
        }
        retriedDecode = true
        requestLoad(download: true)
    }

    private func requestLoad(download: Bool) {
        guard !isReady else { return }
        if download { downloadRequested = true }
        guard downloadTask == nil else { return }
        status = .idle
        downloadTask = Task { [weak self, illustId, quality, metadata, needsFreshFrames, generation] in
            defer {
                if !Task.isCancelled {
                    self?.downloadTask = nil
                    self?.downloadRequested = false
                }
            }
            do {
                let resource = try await UgoiraResourceLoader.shared.load(
                    illustId: illustId,
                    quality: quality,
                    metadata: metadata,
                    refresh: needsFreshFrames,
                    wantsDownload: { [weak self] in self?.generation == generation && self?.downloadRequested == true },
                    onStatus: { [weak self] status in
                        guard self?.generation == generation else { return }
                        self?.status = status
                    }
                )
                guard let self, !Task.isCancelled else { return }
                self.metadata = resource.metadata
                frameDelays = resource.metadata.frames.map(\.delayTimeInterval)
                frameURLs = resource.frames
                status = isReady ? .ready : .idle
                if isReady { self.needsFreshFrames = false }
            } catch {
                guard !Task.isCancelled else { return }
                AppLog.ugoira.error("动图加载失败: \(error.localizedDescription)")
                self?.status = .error(error.localizedDescription)
            }
        }
    }

    func cancelDownload() {
        guard let task = downloadTask else { return }
        generation &+= 1
        task.cancel()
        downloadTask = nil
        downloadRequested = false
        status = .idle
        AppLog.ugoira.info("下载被取消")
    }

    func resetForCacheClear() {
        cancelDownload()
        frameURLs = []
        frameDelays = []
        metadata = nil
        retriedDecode = false
        needsFreshFrames = false
        status = .idle
    }

    static func cleanupLegacyCache() {
        Task.detached(priority: .background) {
            let legacyCacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Ugoira", isDirectory: true)
            if FileManager.default.fileExists(atPath: legacyCacheDir.path) {
                try? FileManager.default.removeItem(at: legacyCacheDir)
            }
        }
    }
}

nonisolated enum UgoiraError: LocalizedError {
    case invalidURL
    case downloadFailed
    case unzipFailed
    case frameNotFound

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "无效的 URL"
        case .downloadFailed:
            return "下载失败"
        case .unzipFailed:
            return "解压失败"
        case .frameNotFound:
            return "帧文件不存在"
        }
    }
}
