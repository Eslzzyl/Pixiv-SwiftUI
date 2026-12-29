import SwiftUI

struct DiscoveryGrid: View {
    let artworks: [DiscoveryArtwork]
    let metrics: GridMetrics
    let revision: UInt
    let destination: (DiscoveryArtwork, IllustDetailTransitionSource?) -> PixivNavigationRoute

    @Environment(\.illustDetailTransitionSource) private var transitionSource

    var body: some View {
        WaterfallGrid(data: artworks, metrics: metrics, aspectRatio: \.safeAspectRatio, revision: revision) { item, width, _ in
            DiscoveryGridCard(item: item, width: width, destination: destination(item, transitionSource))
                .id(transitionSource?.sourceID(for: item.id) ?? AnyHashable(item.id))
        }
        .padding(.horizontal, metrics.horizontalInset)
    }
}

private struct DiscoveryGridCard: View {
    let item: DiscoveryArtwork
    let width: CGFloat
    let destination: PixivNavigationRoute

    @Environment(UserSettingStore.self) private var settings

    var body: some View {
        let aspectRatio = item.safeAspectRatio
        let shouldBlur = item.isMasked || settings.userSetting.shouldBlurIllust(
            xRestrict: item.xRestrict, isSpoiler: item.isSpoiler
        )
        NavigationLink(value: destination) {
            IllustCardSurface(
                title: Text(item.title), author: item.userName, columnWidth: width, aspectRatio: aspectRatio,
                pageCount: item.pageCount, isManga: item.illustType == 1, isUgoira: item.illustType == 2,
                isAI: item.aiType == 2, shouldBlur: shouldBlur
            ) {
                CachedAsyncImage(
                    urlString: item.imageURL, aspectRatio: aspectRatio, idealWidth: width,
                    ugoiraID: item.illustType == 2 ? item.id : nil
                )
                .accessibilityHidden(true)
            } thumbnailStatus: {
                EmptyView()
            } accessory: {
                DiscoveryBookmarkButton(artwork: item)
            }
        }
        .buttonStyle(.plain)
    }
}
