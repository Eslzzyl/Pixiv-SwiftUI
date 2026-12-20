import Foundation
import Kingfisher
import Observation

enum ImageCacheDiskLimit: Int, CaseIterable, Identifiable {
    case megabytes256 = 256
    case megabytes512 = 512
    case gigabytes1 = 1024
    case gigabytes2 = 2048

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .megabytes256, .megabytes512:
            return "\(rawValue) MB"
        case .gigabytes1:
            return "1 GB"
        case .gigabytes2:
            return "2 GB"
        }
    }

    var bytes: Int {
        rawValue * 1024 * 1024
    }
}

@MainActor
@Observable
final class ImageCacheSettingsStore {
    static let shared = ImageCacheSettingsStore()

    private static let diskLimitKey = "image_cache_disk_limit_mb"
    private let defaults: UserDefaults

    private(set) var diskLimit: ImageCacheDiskLimit
    private(set) var isApplying = false
    private(set) var isClearing = false
    private(set) var cacheSize = String(localized: "计算中...")
    @ObservationIgnored private var sizeGeneration = 0

    enum ClearSource: String {
        case settings, profile, menu
    }

    private struct DiskUsage {
        let images: Int64
        let frames: Int64

        var formatted: String {
            let mb = Double(images + frames) / 1024 / 1024
            return mb > 1024 ? String(format: "%.2f GB", mb / 1024) : String(format: "%.2f MB", mb)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedLimit = defaults.integer(forKey: Self.diskLimitKey)
        self.diskLimit = ImageCacheDiskLimit(rawValue: storedLimit) ?? .megabytes512
    }

    private func diskUsage() async throws -> DiskUsage {
        async let images = ImageCache.default.diskStorageSize
        async let frames = UgoiraFrameArchive.diskStorageSize(at: UgoiraResourceLoader.cacheRoot)
        let (imageBytes, frameBytes) = try await (images, frames)
        return DiskUsage(images: Int64(imageBytes), frames: frameBytes)
    }

    func refreshSize() async {
        guard !isClearing else { return }
        sizeGeneration &+= 1
        let generation = sizeGeneration
        do {
            let usage = try await diskUsage()
            guard generation == sizeGeneration, !Task.isCancelled else { return }
            cacheSize = usage.formatted
        } catch {
            guard generation == sizeGeneration, !Task.isCancelled else { return }
            cacheSize = String(localized: "获取失败")
            AppLog.cache.error("读取图片缓存大小失败: \(error)")
        }
    }

    func clearCache(from source: ClearSource) async {
        guard !isClearing else { return }
        isClearing = true
        sizeGeneration &+= 1
        defer { isClearing = false }

        do {
            let before = try await diskUsage()
            AppLog.cache.info("清理图片缓存 source=\(source.rawValue) imageBytes=\(before.images) frameBytes=\(before.frames)")
        } catch {
            AppLog.cache.warning("清理前读取缓存大小失败 source=\(source.rawValue): \(error)")
        }

        ImageCache.default.clearMemoryCache()
        await ImageCache.default.clearDiskCache()
        do {
            try await UgoiraResourceLoader.shared.clearCache()
            let after = try await diskUsage()
            cacheSize = after.formatted
            AppLog.cache.info("图片缓存清理完成 source=\(source.rawValue) imageBytes=\(after.images) frameBytes=\(after.frames)")
        } catch {
            cacheSize = error.localizedDescription
            AppLog.cache.error("图片缓存清理或统计失败 source=\(source.rawValue): \(error)")
        }
    }

    func apply() async {
        await apply(diskLimit: diskLimit)
    }

    func updateDiskLimit(_ limit: ImageCacheDiskLimit) async {
        guard limit != diskLimit else { return }

        diskLimit = limit
        defaults.set(limit.rawValue, forKey: Self.diskLimitKey)
        await apply(diskLimit: limit)
    }

    private func apply(diskLimit: ImageCacheDiskLimit) async {
        isApplying = true
        defer { isApplying = false }

        CacheConfig.configureKingfisher(diskCacheLimit: diskLimit.bytes)
        await withCheckedContinuation { continuation in
            ImageCache.default.cleanExpiredDiskCache {
                continuation.resume()
            }
        }
    }
}
