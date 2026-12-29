import SwiftUI

struct DiscoveryBookmarkButton: View {
    let artwork: DiscoveryArtwork

    @Environment(BookmarkActionService.self) private var bookmarkService
    @Environment(UserSettingStore.self) private var settings
    @Environment(ThemeManager.self) private var theme
    @State private var isBookmarked: Bool
    @State private var isPrivate: Bool
    @State private var isLoading = false
    @State private var feedbackTrigger = 0

    init(artwork: DiscoveryArtwork) {
        self.artwork = artwork
        _isBookmarked = State(initialValue: artwork.isBookmarked)
        _isPrivate = State(initialValue: artwork.bookmarkIsPrivate ?? false)
    }

    private var symbol: String {
        guard isBookmarked else { return "heart" }
        return isPrivate ? "heart.slash.fill" : "heart.fill"
    }

    var body: some View {
        Button(action: toggleBookmark) {
            Group {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: symbol)
                        .foregroundStyle(isBookmarked ? theme.currentColor : .secondary)
                        .font(.system(size: 20))
                }
            }
            .frame(width: 26, height: 26)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
        .accessibilityLabel(isBookmarked ? Text("取消收藏") : Text("收藏"))
        .sensoryFeedback(.impact(weight: .light), trigger: feedbackTrigger)
        .onChange(of: artwork.bookmarkIsPrivate) { _, value in
            guard !isLoading else { return }
            isBookmarked = value != nil
            isPrivate = value ?? false
        }
    }

    private func toggleBookmark() {
        guard !isLoading else { return }
        let wasBookmarked = isBookmarked
        let previousPrivacy = isPrivate
        let desiredPrivacy = settings.userSetting.defaultPrivateLike
        isBookmarked = !wasBookmarked
        isPrivate = !wasBookmarked && desiredPrivacy
        isLoading = true

        Task { @MainActor in
            defer { isLoading = false }
            let succeeded = await bookmarkService.toggleBookmark(
                illustId: artwork.id,
                wasBookmarked: wasBookmarked,
                isPrivate: desiredPrivacy
            )
            guard succeeded else {
                isBookmarked = wasBookmarked
                isPrivate = previousPrivacy
                return
            }
            if wasBookmarked != isBookmarked { feedbackTrigger &+= 1 }
        }
    }
}
