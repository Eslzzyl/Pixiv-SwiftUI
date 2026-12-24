import SwiftUI

struct FavoriteTagContextMenuItem: View {
    let tagName: String
    let requestRemoval: (String) -> Void
    @State private var store = FavoriteTagsStore.shared
    @Environment(ToastPresenter.self) private var toast

    var body: some View {
        Button {
            if store.isFavorite(tagName) {
                requestRemoval(tagName)
            } else {
                addFavorite()
            }
        } label: {
            Label(
                store.isFavorite(tagName) ? String(localized: "取消收藏标签") : String(localized: "收藏标签"),
                systemImage: store.isFavorite(tagName) ? "tag.slash" : "tag"
            )
        }
    }

    private func addFavorite() {
        do {
            try store.add(tagName: tagName)
            toast.show(String(localized: "已收藏标签"))
        } catch {
            toast.show(error.localizedDescription)
        }
    }
}

struct FavoriteTagRemovalConfirmation: ViewModifier {
    @Binding var pendingTag: String?
    @State private var store = FavoriteTagsStore.shared
    @Environment(ToastPresenter.self) private var toast

    func body(content: Content) -> some View {
        content.alert(
            String(localized: "取消收藏标签？"),
            isPresented: Binding(
                get: { pendingTag != nil },
                set: { if !$0 { pendingTag = nil } }
            )
        ) {
            Button(String(localized: "取消"), role: .cancel) {}
            Button(String(localized: "取消收藏"), role: .destructive) {
                removePendingTag()
            }
        } message: {
            Text(String(localized: "取消收藏会清除该标签的本机检查进度。"))
        }
    }

    private func removePendingTag() {
        guard let tagName = pendingTag else { return }
        pendingTag = nil
        do {
            try store.remove(tagName: tagName)
            toast.show(String(localized: "已取消收藏标签"))
        } catch {
            toast.show(error.localizedDescription)
        }
    }
}

extension View {
    func favoriteTagRemovalConfirmation(pendingTag: Binding<String?>) -> some View {
        modifier(FavoriteTagRemovalConfirmation(pendingTag: pendingTag))
    }
}

#Preview {
    FavoriteTagContextMenuPreview()
}

private struct FavoriteTagContextMenuPreview: View {
    @State private var pendingTag: String?

    var body: some View {
        Text("初音ミク")
            .contextMenu {
                FavoriteTagContextMenuItem(
                    tagName: "初音ミク",
                    requestRemoval: { pendingTag = $0 }
                )
            }
            .favoriteTagRemovalConfirmation(pendingTag: $pendingTag)
            .withGlobalToast()
    }
}
