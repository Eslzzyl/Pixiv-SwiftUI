import SwiftUI

struct UserFeedGrid: View {
    let users: [UserPreviews]
    let columnCount: Int
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: columnCount), spacing: 16) {
            ForEach(users) { preview in
                NavigationLink(value: PixivNavigationRoute.user(id: preview.user.id.stringValue)) {
                    UserPreviewCard(userPreview: preview, accentColor: themeManager.currentColor)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
    }
}

#Preview {
    UserFeedGrid(users: [], columnCount: 2)
        .environment(ThemeManager(userSettingStore: .shared))
}
