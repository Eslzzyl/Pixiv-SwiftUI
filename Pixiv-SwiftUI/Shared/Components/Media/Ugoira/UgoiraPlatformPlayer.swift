import SwiftUI
import Kingfisher
import QuartzCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct UgoiraPlatformPlayer {
    let session: UgoiraFrameCache.PlaybackSession
    let frameDelays: [TimeInterval]
    let isPlaying: Bool
    let onFirstFrame: (KFCrossPlatformImage) -> Void
    #if os(iOS)
    @Environment(\.viewerImageSink) private var viewerImageSink
    #endif

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator: NSObject {
        #if os(iOS)
        weak var imageView: UIImageView?
        var sink: ViewerImageSink?
        #else
        weak var imageView: NSImageView?
        #endif
        private var session: UgoiraFrameCache.PlaybackSession?
        private var delays: [TimeInterval] = []
        private var index = 0
        private var isPlaying = false
        private var displayLink: CADisplayLink?
        private var deadline: CFTimeInterval = 0
        private var pending: Task<Void, Never>?
        private var firstFrame: ((KFCrossPlatformImage) -> Void)?

        func update(_ player: UgoiraPlatformPlayer, active: Bool = true) {
            let changed = session !== player.session
            let playing = player.isPlaying && active
            let resuming = playing && !isPlaying
            if changed {
                if session?.frameURLs != player.session.frameURLs { index = 0 }
                session = player.session
                delays = player.frameDelays
                firstFrame = player.onFirstFrame
            }
            isPlaying = playing
            if !playing || changed { pauseClock() }
            if changed || resuming {
                #if os(iOS)
                if let position = sink?.sources.playbackIndex, player.session.frameURLs.indices.contains(position) {
                    index = position
                }
                #endif
                requestFrame(index)
            }
        }

        private func requestFrame(_ next: Int) {
            guard let session, !session.isStopped else { return }
            pending?.cancel()
            pending = nil
            if let image = session.imageIfLoaded(at: next) {
                display(image, at: next)
                return
            }
            pending = Task { @MainActor [weak self] in
                let image = await session.image(at: next)
                guard let self, !Task.isCancelled, self.session === session else { return }
                self.pending = nil
                if let image {
                    self.display(image, at: next)
                } else {
                    self.pauseClock()
                }
            }
        }

        private func display(_ image: KFCrossPlatformImage, at next: Int) {
            guard let session else { return }
            index = next
            imageView?.image = image
            #if os(iOS)
            if let sink, (sink.sources.coveredIndex == sink.index) == sink.isFullscreen {
                sink.sources.recordFrame(image, at: next, for: sink.index)
            }
            #endif
            if let callback = firstFrame {
                firstFrame = nil
                Task { @MainActor [weak self] in
                    guard self?.session === session, !session.isStopped else { return }
                    callback(image)
                }
            }
            guard isPlaying, session.frameURLs.count > 1 else { return }
            session.prefetch(after: next)
            if displayLink == nil {
                guard let imageView else { return }
                let selector = #selector(tick(_:))
                #if os(iOS)
                let link = CADisplayLink(target: self, selector: selector)
                #else
                let link = imageView.displayLink(target: self, selector: selector)
                #endif
                link.add(to: .main, forMode: .common)
                displayLink = link
                deadline = CACurrentMediaTime() + duration(at: next)
            }
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard link.timestamp >= deadline, pending == nil, let session else { return }
            var next = index
            deadline = max(deadline, link.timestamp - 1)
            repeat {
                next = (next + 1) % session.frameURLs.count
                deadline += duration(at: next)
            } while deadline <= link.timestamp
            requestFrame(next)
        }

        private func duration(at position: Int) -> TimeInterval {
            guard delays.indices.contains(position), delays[position].isFinite else { return 1.0 / 60 }
            return max(delays[position], 1.0 / 60)
        }

        private func pauseClock() {
            displayLink?.invalidate()
            displayLink = nil
        }

        func stop() {
            pauseClock()
            pending?.cancel()
            session?.stop()
            session = nil
        }
    }
}

#if os(iOS)
extension UgoiraPlatformPlayer: UIViewRepresentable {
    func makeUIView(context: Context) -> UIImageView {
        let imageView = UIImageView()
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        return imageView
    }

    func updateUIView(_ imageView: UIImageView, context: Context) {
        context.coordinator.imageView = imageView
        context.coordinator.sink = viewerImageSink
        let active = viewerImageSink.map { ($0.sources.coveredIndex == $0.index) == $0.isFullscreen } ?? true
        context.coordinator.update(self, active: active)
    }

    static func dismantleUIView(_ view: UIImageView, coordinator: Coordinator) { coordinator.stop() }
}
#else
extension UgoiraPlatformPlayer: NSViewRepresentable {
    func makeNSView(context: Context) -> NSImageView {
        let imageView = NSImageView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        return imageView
    }

    func updateNSView(_ imageView: NSImageView, context: Context) {
        context.coordinator.imageView = imageView
        context.coordinator.update(self)
    }

    static func dismantleNSView(_ view: NSImageView, coordinator: Coordinator) { coordinator.stop() }
}
#endif
