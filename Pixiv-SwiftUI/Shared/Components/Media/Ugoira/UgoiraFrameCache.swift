import Foundation
import ImageIO
import Kingfisher
#if os(iOS)
import UIKit
#else
import AppKit
#endif

@MainActor
final class UgoiraFrameCache {
    static let shared = UgoiraFrameCache()

    #if os(iOS)
    private let budget = 64 * 1024 * 1024
    private var memoryWarningObserver: NSObjectProtocol?
    #else
    private let budget = 128 * 1024 * 1024
    #endif
    private let buffers = NSHashTable<Buffer>.weakObjects()
    private var availableSlots = 3
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private init() {
        #if os(iOS)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.removeAll() }
        }
        #endif
    }

    func removeAll() {
        for buffer in buffers.allObjects { buffer.clear() }
    }

    private func attach(_ urls: [URL], pixels: Int, scale: CGFloat) -> Buffer {
        if let buffer = buffers.allObjects.first(where: {
            $0.pixels == pixels && $0.scale == scale && $0.urls == urls
        }) {
            buffer.clients += 1
            return buffer
        }
        let buffer = Buffer(urls: urls, pixels: pixels, scale: scale)
        buffers.add(buffer)
        rebalance()
        return buffer
    }

    private func detach(_ buffer: Buffer) {
        buffer.clients -= 1
        guard buffer.clients == 0 else { return }
        buffers.remove(buffer)
        buffer.clear()
        rebalance()
    }

    private func rebalance() {
        let active = buffers.allObjects
        for buffer in active { buffer.setBudget(budget / active.count) }
    }

    private func decode(_ url: URL, pixels: Int) async -> CGImage? {
        if availableSlots > 0 {
            availableSlots -= 1
        } else {
            await withCheckedContinuation { waiters.append($0) }
        }
        defer {
            if waiters.isEmpty {
                availableSlots += 1
            } else {
                waiters.removeFirst().resume()
            }
        }
        guard !Task.isCancelled else { return nil }
        return await Self.decode(url, pixels: pixels)
    }

    @concurrent
    private static func decode(_ url: URL, pixels: Int) async -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else { return nil }
        let thumbnail: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail as CFDictionary)
    }

    @MainActor
    private final class Buffer {
        struct Frame {
            let image: KFCrossPlatformImage
            let bytes: Int
        }

        let urls: [URL]
        let pixels: Int
        let scale: CGFloat
        var clients = 1
        private var budget = 0
        private var largestFrame = 0
        private var underPressure = false
        private var capacity = 0
        private var position = 0
        private var frames: [Int: Frame] = [:]
        private var requests: [Int: Task<KFCrossPlatformImage?, Never>] = [:]
        private var filling: Task<Void, Never>?
        private var generation = 0
        private(set) var bytes = 0
        private(set) var peakBytes = 0
        private(set) var dimensions = CGSize.zero
        private(set) var decodes = 0
        private(set) var decodedIndices = Set<Int>()

        init(urls: [URL], pixels: Int, scale: CGFloat) {
            self.urls = urls
            self.pixels = pixels
            self.scale = scale
        }

        private var fits: Bool { capacity >= urls.count }
        private var ahead: Int { capacity > 1 ? min(3, max(1, capacity / 4)) : 0 }
        private var retainedPrefix: Int { max(0, capacity - ahead - 1) }

        func setBudget(_ budget: Int) {
            self.budget = budget
            guard largestFrame > 0 else { return }
            capacity = min(underPressure ? 2 : urls.count, urls.count, budget / largestFrame)
            guard !fits else { return }
            filling?.cancel()
            filling = nil
            for index in frames.keys where !shouldKeep(index) { discard(index) }
        }

        private func shouldKeep(_ index: Int) -> Bool {
            fits || index < retainedPrefix || (capacity > 0 && (index - position + urls.count) % urls.count <= ahead)
        }

        private func discard(_ index: Int) {
            if let frame = frames.removeValue(forKey: index) { bytes -= frame.bytes }
        }

        func current(_ index: Int) -> KFCrossPlatformImage? {
            if position != index {
                let previous = position
                position = index
                if !fits {
                    for offset in 0...ahead {
                        let old = (previous + offset) % urls.count
                        if !shouldKeep(old) { discard(old) }
                    }
                }
            }
            return frames[index]?.image
        }

        func request(_ index: Int, priority: TaskPriority) -> Task<KFCrossPlatformImage?, Never> {
            if let task = requests[index] { return task }
            let task = Task<KFCrossPlatformImage?, Never>(priority: priority) { [weak self, generation] in
                guard let self, !Task.isCancelled else { return nil }
                defer { if generation == self.generation { requests[index] = nil } }
                guard let decoded = await UgoiraFrameCache.shared.decode(urls[index], pixels: pixels) else { return nil }
                let size = CGSize(width: decoded.width, height: decoded.height)
                #if os(iOS)
                let image = UIImage(cgImage: decoded, scale: scale, orientation: .up)
                #else
                let image = NSImage(cgImage: decoded, size: NSSize(width: size.width / scale, height: size.height / scale))
                #endif
                guard generation == self.generation else { return image }
                decodes += 1
                decodedIndices.insert(index)
                let cost = decoded.bytesPerRow * decoded.height
                if cost > largestFrame {
                    largestFrame = cost
                    dimensions = size
                    setBudget(budget)
                }
                if shouldKeep(index) {
                    frames[index] = Frame(image: image, bytes: cost)
                    bytes += cost
                    peakBytes = max(peakBytes, bytes)
                }
                return image
            }
            requests[index] = task
            return task
        }

        func prefetch(after index: Int) {
            guard ahead > 0, frames.count < urls.count else { return }
            for offset in 1...ahead {
                let next = (index + offset) % urls.count
                if requests[next] == nil, frames[next] == nil {
                    _ = request(next, priority: .utility)
                }
            }
            guard fits, filling == nil, urls.count > ahead + 1 else { return }
            filling = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                for offset in (ahead + 1)..<urls.count {
                    guard !Task.isCancelled else { return }
                    let next = (index + offset) % urls.count
                    if frames[next] == nil { _ = await request(next, priority: .utility).value }
                }
            }
        }

        func clear() {
            generation &+= 1
            filling?.cancel()
            filling = nil
            if clients == 0 {
                for request in requests.values { request.cancel() }
            }
            requests.removeAll()
            frames.removeAll()
            bytes = 0
            underPressure = true
            setBudget(budget)
        }
    }

    @MainActor
    final class PlaybackSession {
        private let buffer: Buffer
        var frameURLs: [URL] { buffer.urls }
        private var onDecodeFailure: (() -> Void)?
        private(set) var isStopped = false
        private var lookups = 0
        private var hits = 0
        private let initialDecodes: Int
        private let initialUnique: Int

        init(frameURLs: [URL], pixels: Int, displayScale: CGFloat, onDecodeFailure: (() -> Void)?) {
            buffer = UgoiraFrameCache.shared.attach(frameURLs, pixels: pixels, scale: max(displayScale, 1))
            initialDecodes = buffer.decodes
            initialUnique = buffer.decodedIndices.count
            self.onDecodeFailure = onDecodeFailure
        }

        func imageIfLoaded(at index: Int) -> KFCrossPlatformImage? {
            guard !isStopped else { return nil }
            lookups += 1
            let image = buffer.current(index)
            if image != nil { hits += 1 }
            return image
        }

        func image(at index: Int) async -> KFCrossPlatformImage? {
            guard !isStopped, !Task.isCancelled else { return nil }
            if let image = buffer.current(index) { return image }
            let image = await buffer.request(index, priority: .userInitiated).value
            guard !isStopped, !Task.isCancelled else { return nil }
            if image == nil {
                let callback = onDecodeFailure
                stop()
                callback?()
            }
            return image
        }

        func prefetch(after index: Int) {
            guard !isStopped else { return }
            buffer.prefetch(after: index)
        }

        func stop() {
            guard !isStopped else { return }
            isStopped = true
            onDecodeFailure = nil
            let resource = frameURLs.first?.deletingLastPathComponent().lastPathComponent ?? ""
            let decodes = buffer.decodes - initialDecodes
            let repeated = decodes - (buffer.decodedIndices.count - initialUnique)
            let size = buffer.dimensions
            let rate = hits * 100 / max(1, lookups)
            AppLog.ugoira.info("""
                播放统计 resource=\(resource) frames=\(frameURLs.count) size=\(Int(size.width))x\(Int(size.height)) \
                peakBytes=\(buffer.peakBytes) hits=\(hits)/\(lookups) hitRate=\(rate)% decodes=\(decodes) repeatedDecodes=\(repeated)
                """)
            UgoiraFrameCache.shared.detach(buffer)
        }
    }
}
