import SwiftUI

struct GridMetrics: Equatable {
    let contentWidth: CGFloat
    let columnCount: Int
    let columnWidth: CGFloat
    let spacing: CGFloat
    let horizontalInset: CGFloat

    init(containerWidth: CGFloat, userSetting: UserSetting?, horizontalInset: CGFloat = 12, spacing: CGFloat = 12) {
        let inset = min(horizontalInset, max(0, containerWidth / 2))
        let width = max(0, containerWidth - inset * 2)
        self.init(contentWidth: width, columns: ResponsiveGrid.columnCount(for: width, userSetting: userSetting, spacing: spacing),
                  spacing: spacing, horizontalInset: inset)
    }

    static func users(containerWidth: CGFloat, horizontalInset: CGFloat = 16, spacing: CGFloat = 16) -> Self {
        let inset = min(horizontalInset, max(0, containerWidth / 2))
        let width = max(0, containerWidth - inset * 2)
        let count = min(4, max(1, Int((width + spacing) / (190 + spacing))))
        return Self(contentWidth: width, columns: count, spacing: spacing, horizontalInset: inset)
    }

    init(contentWidth: CGFloat, columns: Int, spacing: CGFloat, horizontalInset: CGFloat = 0) {
        let width = max(0, contentWidth)
        let capacity = max(1, Int((width + spacing) / (50 + spacing)))
        let count = min(max(1, columns), capacity)
        self.contentWidth = width
        self.horizontalInset = horizontalInset
        self.spacing = spacing
        self.columnCount = count
        self.columnWidth = (width - CGFloat(count - 1) * spacing) / CGFloat(count)
    }
}
