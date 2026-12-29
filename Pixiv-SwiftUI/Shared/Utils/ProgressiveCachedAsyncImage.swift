import Foundation
import SwiftUI
import Kingfisher

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

struct ProgressiveCachedAsyncImage: View {
    enum ProgressPresentation {
        case inline
        case external
    }

    struct LoadingProgress: Equatable, Sendable {
        let targetURL: String
        let fractionCompleted: Double?
    }

    struct LoadingProgressPreferenceKey: PreferenceKey {
        static var defaultValue: LoadingProgress? { nil }

        static func reduce(value: inout LoadingProgress?, nextValue: () -> LoadingProgress?) {
            value = nextValue() ?? value
        }
    }

    let targetURL: String
    let fallbackURLs: [String]
    let aspectRatio: CGFloat?
    let contentMode: SwiftUI.ContentMode
    let idealWidth: CGFloat?
    let expiration: CacheExpiration
    let onSizeChange: ((CGSize) -> Void)?
    let priority: Float
    let showsProgressRing: Bool
    let progressPresentation: ProgressPresentation
    let allowFallback: Bool?

    @State private var displayedURL: String?
    @State private var animateDisplayedImage = true
    @State private var loadedImage: KFCrossPlatformImage?
    @State private var loadedImageURL: String?
    @State private var targetProgress: Double?
    @State private var targetRequestID: UUID?
    @State private var progressAttachmentID: UUID?
    @State private var hasCachedTarget = false
    @Environment(\.displayScale) private var displayScale
    @Environment(UserSettingStore.self) private var userSettingStore: UserSettingStore?
    #if os(iOS)
    @Environment(\.viewerImageSink) private var viewerImageSink
    #endif

    private var isFallbackEnabled: Bool {
        if let allowFallback {
            return allowFallback
        }
        return (userSettingStore ?? UserSettingStore.shared).userSetting.progressiveQualityFallback
    }

    private var effectiveFallbackURLs: [String] {
        isFallbackEnabled ? fallbackURLs : []
    }

    private var loadingProgress: LoadingProgress? {
        guard showsProgressRing, targetRequestID != nil, loadedImageURL != targetURL else { return nil }
        return LoadingProgress(targetURL: targetURL, fractionCompleted: targetProgress)
    }

    private struct TaskIdentifier: Hashable, Sendable {
        let targetURL: String
        let isFallbackEnabled: Bool
    }
    private struct ProgressAttachmentIdentifier: Hashable, Sendable {
        let targetURL: String
        let attachmentID: UUID?
    }

    init(
        targetURL: String,
        fallbackURLs: [String] = [],
        aspectRatio: CGFloat? = nil,
        contentMode: SwiftUI.ContentMode = .fit,
        idealWidth: CGFloat? = nil,
        expiration: CacheExpiration? = nil,
        priority: Float = ImageRequestPriority.visible,
        showsProgressRing: Bool = true,
        progressPresentation: ProgressPresentation = .inline,
        allowFallback: Bool? = nil,
        seedImage: KFCrossPlatformImage? = nil,
        onSizeChange: ((CGSize) -> Void)? = nil
    ) {
        self.targetURL = targetURL
        self.fallbackURLs = fallbackURLs
        self.aspectRatio = aspectRatio
        self.contentMode = contentMode
        self.idealWidth = idealWidth
        self.expiration = expiration ?? .days(7)
        self.priority = priority
        self.showsProgressRing = showsProgressRing
        self.progressPresentation = progressPresentation
        self.allowFallback = allowFallback
        self.onSizeChange = onSizeChange
        _displayedURL = State(initialValue: nil)
        _loadedImage = State(initialValue: seedImage)
    }

    var body: some View {
        let progress = loadingProgress
        ZStack(alignment: .bottomLeading) {
            if let loadedImage {
                #if canImport(UIKit)
                Image(uiImage: loadedImage)
                    .resizable()
                    .transition(animateDisplayedImage ? .opacity : .identity)
                #elseif canImport(AppKit)
                Image(nsImage: loadedImage)
                    .resizable()
                    .transition(animateDisplayedImage ? .opacity : .identity)
                #endif
            } else {
                placeholderView
            }

            if progressPresentation == .inline, let progress {
                ImageLoadProgressRing(progress: progress.fractionCompleted)
                    .padding(8)
            }
        }
        .aspectRatio(aspectRatio, contentMode: contentMode)
        .clipped()
        .preference(
            key: LoadingProgressPreferenceKey.self,
            value: progressPresentation == .external ? progress : nil
        )
        .onChange(of: priority) { previous, current in
            guard current > previous, let url = URL(string: targetURL) else { return }
            if showsProgressRing, targetRequestID == nil, loadedImageURL != targetURL {
                progressAttachmentID = UUID()
            }
            Task { await DirectImageDataProvider.promote(url: url, to: current) }
        }
        .task(id: TaskIdentifier(targetURL: targetURL, isFallbackEnabled: isFallbackEnabled)) {
            if showsProgressRing {
                targetProgress = nil
                targetRequestID = nil
            }
            hasCachedTarget = false
            let cachedURL = await ImageCacheLookup.shared.firstCachedURL(
                targetURL: targetURL,
                fallbackURLs: effectiveFallbackURLs
            )
            guard !Task.isCancelled else { return }
            hasCachedTarget = cachedURL == targetURL

            let isSameImage: Bool
            if let displayedURL {
                isSameImage = imageCandidates.contains(displayedURL)
            } else {
                isSameImage = false
            }
            let hasSeedImage = loadedImage != nil && loadedImageURL == nil
            if !isSameImage {
                if displayedURL != cachedURL {
                    displayedURL = cachedURL
                }
                if cachedURL == nil && !hasSeedImage {
                    loadedImage = nil
                    loadedImageURL = nil
                }
            }
            let hasDisplayedImage = displayedURL != nil
            if animateDisplayedImage != !hasDisplayedImage {
                animateDisplayedImage = !hasDisplayedImage
            }
            await loadBestAvailableImage(cachedURL: cachedURL, trackProgress: showsProgressRing)
        }
        .onChange(of: showsProgressRing) { _, isVisible in
            if isVisible {
                if targetRequestID == nil, loadedImageURL != targetURL {
                    progressAttachmentID = UUID()
                }
                if let url = URL(string: targetURL) {
                    Task {
                        await DirectImageDataProvider.promote(
                            url: url,
                            to: max(priority, ImageRequestPriority.visible)
                        )
                    }
                }
            } else {
                progressAttachmentID = nil
                targetRequestID = nil
                targetProgress = nil
            }
        }
        .onChange(of: targetURL) { _, _ in
            progressAttachmentID = showsProgressRing ? UUID() : nil
            targetRequestID = nil
            targetProgress = nil
        }
        .task(id: ProgressAttachmentIdentifier(targetURL: targetURL, attachmentID: progressAttachmentID)) {
            guard progressAttachmentID != nil, showsProgressRing else { return }
            await attachVisibleProgress()
        }
    }

    private func loadImage(
        urlString: String,
        trackProgress: Bool
    ) async -> KFCrossPlatformImage? {
        guard !Task.isCancelled, let url = URL(string: urlString), !urlString.isEmpty else { return nil }

        let requestID = trackProgress && urlString == targetURL && !hasCachedTarget ? UUID() : nil
        if let requestID {
            targetRequestID = requestID
            targetProgress = nil
        }
        defer {
            if let requestID, targetRequestID == requestID {
                targetRequestID = nil
                targetProgress = nil
            }
        }

        let onProgress: (@MainActor @Sendable (Double?) -> Void)?
        if let requestID {
            onProgress = { @MainActor progress in
                guard showsProgressRing, targetRequestID == requestID else { return }
                targetProgress = progress
            }
        } else {
            onProgress = nil
        }
        return await ProgressiveImageRequest(
            idealWidth: idealWidth,
            aspectRatio: aspectRatio,
            displayScale: displayScale,
            expiration: expiration,
            priority: priority
        ).load(url, onProgress: onProgress)
    }

    private func attachVisibleProgress() async {
        guard showsProgressRing,
              progressAttachmentID != nil,
              targetRequestID == nil,
              loadedImageURL != targetURL,
              !hasCachedTarget,
              !Task.isCancelled
        else {
            return
        }

        let image = await loadImage(urlString: targetURL, trackProgress: true)
        guard !Task.isCancelled, showsProgressRing, let image else { return }
        applyLoadedImage(image, url: targetURL)
        if displayedURL != targetURL {
            displayedURL = targetURL
        }
    }
}

@MainActor
struct ProgressiveImageRequest {
    let idealWidth: CGFloat?
    let aspectRatio: CGFloat?
    let displayScale: CGFloat
    let expiration: CacheExpiration
    let priority: Float

    func load(_ url: URL, onProgress: (@MainActor @Sendable (Double?) -> Void)? = nil) async -> KFCrossPlatformImage? {
        try? await ImageRequestCoordinator.shared.retrieve(
            url: url,
            processor: downsamplingProcessor,
            expiration: expiration,
            priority: priority,
            onProgress: onProgress
        ).image
    }

    private var downsamplingProcessor: PixivDownsamplingImageProcessor? {
        guard let idealWidth, idealWidth > 0 else { return nil }

        let scale = displayScale > 0 ? displayScale : 2.0

        let targetWidth = idealWidth * scale
        let safeAspectRatio = aspectRatio.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? 1
        let targetHeight = targetWidth / safeAspectRatio
        let targetSize = CGSize(width: targetWidth, height: targetHeight)
        guard targetSize.width >= 50, targetSize.height >= 50 else { return nil }
        return PixivDownsamplingImageProcessor(size: targetSize)
    }

}

extension ProgressiveCachedAsyncImage {
    private var imageCandidates: [String] {
        var seenURLs = Set<String>()
        return ([targetURL] + effectiveFallbackURLs).filter { url in
            guard !url.isEmpty, URL(string: url) != nil else { return false }
            return seenURLs.insert(url).inserted
        }
    }

    @ViewBuilder
    private var placeholderView: some View {
        let safeAspectRatio = (aspectRatio ?? 0) > 0 ? (aspectRatio ?? 1.0) : 1.0
        Rectangle()
            .fill(Color.gray.opacity(0.2))
            .aspectRatio(safeAspectRatio, contentMode: .fill)
    }

    private func loadBestAvailableImage(cachedURL: String?, trackProgress: Bool) async {
        let candidates = imageCandidates
        guard !candidates.isEmpty else { return }
        let hasDisplayedImage = loadedImage != nil

        if hasDisplayedImage {
            guard displayedURL != targetURL || loadedImageURL != targetURL else {
                return
            }

            await loadFirstAvailableImage(from: candidates[...], trackProgress: trackProgress)
            return
        }

        if let cachedURL, let cachedIndex = candidates.firstIndex(of: cachedURL) {
            guard let image = await loadImage(urlString: cachedURL, trackProgress: trackProgress) else {
                await loadFirstAvailableImage(from: candidates[...], trackProgress: trackProgress)
                return
            }
            guard !Task.isCancelled else { return }

            if !animateDisplayedImage {
                animateDisplayedImage = true
            }
            applyLoadedImage(image, url: cachedURL)
            if displayedURL != cachedURL {
                displayedURL = cachedURL
            }

            guard cachedIndex > 0 else {
                return
            }

            await loadFirstAvailableImage(from: candidates[..<cachedIndex], trackProgress: trackProgress)
            return
        }

        guard !Task.isCancelled else { return }
        if !animateDisplayedImage {
            animateDisplayedImage = true
        }
        await loadFirstAvailableImage(from: candidates[...], trackProgress: trackProgress)
    }

    private func applyLoadedImage(_ image: KFCrossPlatformImage, url: String) {
        let shouldReportSize = loadedImage == nil || url == targetURL
        let shouldApplyImage = loadedImage == nil || loadedImageURL != url
        if shouldApplyImage {
            loadedImage = image
            loadedImageURL = url
            #if os(iOS)
            viewerImageSink?(image)
            #endif
        }
        if shouldReportSize {
            onSizeChange?(CGSize(width: image.size.width, height: image.size.height))
        }
    }

    private func loadFirstAvailableImage(
        from candidates: ArraySlice<String>,
        trackProgress: Bool
    ) async {
        for url in candidates {
            guard !Task.isCancelled else { return }

            if let image = await loadImage(urlString: url, trackProgress: trackProgress) {
                guard !Task.isCancelled else { return }
                if animateDisplayedImage {
                    animateDisplayedImage = false
                }
                applyLoadedImage(image, url: url)
                if displayedURL != url {
                    displayedURL = url
                }
                return
            }
        }
    }

}

struct ProgressiveMultiPageAsyncImage: View {
    let illust: Illusts
    let targetQuality: Int
    let currentPage: Int
    let aspectRatio: CGFloat?
    let idealWidth: CGFloat?
    let expiration: CacheExpiration
    let allowFallback: Bool?
    let seedImage: KFCrossPlatformImage?
    let onSizeChange: ((CGSize) -> Void)?

    init(
        illust: Illusts,
        targetQuality: Int,
        currentPage: Int,
        aspectRatio: CGFloat?,
        idealWidth: CGFloat? = nil,
        expiration: CacheExpiration,
        allowFallback: Bool? = nil,
        seedImage: KFCrossPlatformImage? = nil,
        onSizeChange: ((CGSize) -> Void)? = nil
    ) {
        self.illust = illust
        self.targetQuality = targetQuality
        self.currentPage = currentPage
        self.aspectRatio = aspectRatio
        self.idealWidth = idealWidth
        self.expiration = expiration
        self.allowFallback = allowFallback
        self.seedImage = seedImage
        self.onSizeChange = onSizeChange
    }

    var body: some View {
        let targetURL = ImageURLHelper.getPageImageURL(from: illust, page: currentPage, quality: targetQuality) ?? ""
        let fallbackURLs = ImageQualityHelper.getLowerQualityPageURLs(
            from: illust,
            targetQuality: targetQuality,
            page: currentPage
        )

        ProgressiveCachedAsyncImage(
            targetURL: targetURL,
            fallbackURLs: fallbackURLs,
            aspectRatio: aspectRatio,
            contentMode: .fit,
            idealWidth: idealWidth,
            expiration: expiration,
            allowFallback: allowFallback,
            seedImage: seedImage,
            onSizeChange: onSizeChange
        )
    }
}
