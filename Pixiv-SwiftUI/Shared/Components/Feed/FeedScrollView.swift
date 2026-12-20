import SwiftUI

struct FeedScrollView<Content: View>: View {
    let refresh: @MainActor @Sendable () async -> Void
    @ViewBuilder let content: (GridMetrics) -> Content
    @Environment(UserSettingStore.self) private var settings
    @State private var width: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if width > 0 {
                    content(GridMetrics(containerWidth: width, userSetting: settings.userSetting))
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { value in
                if value > 0 { width = value }
            }
        }
        .feedRefreshable(refresh)
        .illustDetailNavigationSourceScope()
    }
}

#Preview {
    FeedScrollView(refresh: {}) { metrics in
        SkeletonIllustWaterfallGrid(columnCount: metrics.columnCount, width: metrics.contentWidth)
            .padding(.horizontal, metrics.horizontalInset)
    }
    .environment(UserSettingStore.shared)
}
