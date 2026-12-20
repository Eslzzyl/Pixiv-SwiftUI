import SwiftUI

struct BookmarkPresentation {
    let isDeleted: Bool
    let showStatus: Bool
    private let quality: BookmarkCacheQuality?

    init(record: BookmarkCache?, isDeleted: Bool, enabled: Bool) {
        self.isDeleted = isDeleted
        self.showStatus = enabled && record != nil
        self.quality = enabled && record?.imagePreloaded == true ? record?.quality : nil
    }

    var isCached: Bool { quality != nil }

    func cachedURL(for illust: Illusts) -> String? {
        switch quality {
        case .original: illust.metaSinglePage?.originalImageUrl ?? illust.imageUrls.large
        case .large: illust.imageUrls.large
        case .medium: illust.imageUrls.medium
        case nil: nil
        }
    }

    @ViewBuilder
    var label: some View {
        if let quality {
            Text(quality.displayName).badgeStyle()
        } else {
            Text("未缓存").font(.caption2).foregroundStyle(.secondary).badgeStyle()
        }
    }
}
