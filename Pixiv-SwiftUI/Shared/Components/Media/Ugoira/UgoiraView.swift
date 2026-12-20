import SwiftUI
import Kingfisher

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct UgoiraView: View {
    let frameURLs: [URL]
    let frameDelays: [TimeInterval]
    let aspectRatio: CGFloat
    let expiration: CacheExpiration
    let thumbnailURL: String?
    let seedImage: KFCrossPlatformImage?
    let fallbackURLs: [String]
    let onDecodeFailure: (() -> Void)?
    let onSizeChange: ((CGSize) -> Void)?
    let isPlaying: Bool

    @Environment(\.displayScale) private var displayScale
    @State private var playbackSession: UgoiraFrameCache.PlaybackSession?
    @State private var hasRenderedFrame = false
    #if os(iOS)
    @Environment(\.viewerImageSink) private var viewerImageSink
    #endif

    init(
        frameURLs: [URL],
        frameDelays: [TimeInterval],
        aspectRatio: CGFloat,
        expiration: CacheExpiration = .hours(1),
        thumbnailURL: String? = nil,
        isPlaying: Bool = true,
        seedImage: KFCrossPlatformImage? = nil,
        fallbackURLs: [String] = [],
        onDecodeFailure: (() -> Void)? = nil,
        onSizeChange: ((CGSize) -> Void)? = nil
    ) {
        self.frameURLs = frameURLs
        self.frameDelays = frameDelays
        self.aspectRatio = aspectRatio
        self.expiration = expiration
        self.thumbnailURL = thumbnailURL
        self.isPlaying = isPlaying
        self.seedImage = seedImage
        self.fallbackURLs = fallbackURLs
        self.onDecodeFailure = onDecodeFailure
        self.onSizeChange = onSizeChange
    }

    @ViewBuilder
    private var thumbnail: some View {
        #if os(iOS)
        let fullscreenImage = viewerImageSink.flatMap { $0.sources.image(for: $0.index) }
        #else
        let fullscreenImage: NSImage? = nil
        #endif
        let image = seedImage ?? fullscreenImage
        if let thumbnailURL, !thumbnailURL.isEmpty {
            ProgressiveCachedAsyncImage(
                targetURL: thumbnailURL,
                fallbackURLs: fallbackURLs,
                aspectRatio: aspectRatio,
                contentMode: .fit,
                expiration: expiration,
                showsProgressRing: false,
                seedImage: image
            )
        } else if let image {
            #if os(iOS)
            Image(uiImage: image).resizable().scaledToFit()
            #else
            Image(nsImage: image).resizable().scaledToFit()
            #endif
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let targetSize = geometry.size
            let key = FramePreparationKey(frameURLs: frameURLs, targetSize: targetSize, displayScale: displayScale)
            ZStack {
                if !hasRenderedFrame {
                    thumbnail
                }
                if let playbackSession {
                    UgoiraPlatformPlayer(
                        session: playbackSession,
                        frameDelays: frameDelays,
                        isPlaying: isPlaying,
                        onFirstFrame: { image in
                            guard !hasRenderedFrame else { return }
                            if image.size.width > 0, image.size.height > 0 {
                                onSizeChange?(image.size)
                            }
                            hasRenderedFrame = true
                        }
                    )
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .task(id: key) {
                guard !Task.isCancelled else { return }
                playbackSession?.stop()
                guard !frameURLs.isEmpty, targetSize.width > 0, targetSize.height > 0 else {
                    playbackSession = nil
                    hasRenderedFrame = false
                    return
                }
                if playbackSession?.frameURLs != frameURLs { hasRenderedFrame = false }
                playbackSession = UgoiraFrameCache.PlaybackSession(
                    frameURLs: frameURLs,
                    pixels: key.pixelBucket,
                    displayScale: displayScale,
                    onDecodeFailure: onDecodeFailure
                )
            }
        }
        .aspectRatio(aspectRatio, contentMode: .fit)
        .onDisappear {
            playbackSession?.stop()
            playbackSession = nil
            hasRenderedFrame = false
        }
    }
}

private struct FramePreparationKey: Equatable {
    let frameURLs: [URL]
    let pixelBucket: Int
    let displayScale: CGFloat

    init(frameURLs: [URL], targetSize: CGSize, displayScale: CGFloat) {
        self.frameURLs = frameURLs
        self.displayScale = displayScale
        let maxDim = max(targetSize.width, targetSize.height) * max(displayScale, 1)
        self.pixelBucket = max(0, Int((maxDim / 32.0).rounded(.up)) * 32)
    }
}

#Preview {
    UgoiraView(
        frameURLs: [],
        frameDelays: [0.1, 0.1, 0.1],
        aspectRatio: 1.5
    )
    .frame(width: 300, height: 200)
}
