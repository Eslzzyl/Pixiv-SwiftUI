import SwiftUI

/// 搜索建议视图，用于在搜索栏中显示提示、快捷跳转等
struct SearchSuggestionView: View {
    var store: SearchStore
    var accountStore: AccountStore
    @Binding var pendingIllustId: Int?
    @Binding var pendingUserId: String?
    var triggerHaptic: () -> Void
    var copyToClipboard: (String) -> Void
    var addBlockedTag: (String, String?) -> Void
    @State private var editingTag: TagCustomizationTarget?
    @State private var pendingFavoriteTagRemoval: String?

    var body: some View {
        Group {
            // ID 快捷跳转部分
            if let number = store.suggestedID, accountStore.isLoggedIn {
                Section("ID 快捷跳转") {
                    // 跳转至插画详情
                    Button {
                        triggerHaptic()
                        pendingIllustId = number
                        // 跳转 ID 时不需要保持搜索建议，清空搜索词
                        store.searchText = ""
                    } label: {
                        Label {
                            HStack {
                                Text("查看插画")
                                Spacer()
                                Text(String(number))
                                    .foregroundColor(.secondary)
                            }
                        } icon: {
                            Image(systemName: "photo")
                        }
                    }

                    // 跳转至用户详情
                    Button {
                        triggerHaptic()
                        pendingUserId = String(number)
                        // 跳转 ID 时不需要保持搜索建议，清空搜索词
                        store.searchText = ""
                    } label: {
                        Label {
                            HStack {
                                Text("查看作者")
                                Spacer()
                                Text(String(number))
                                    .foregroundColor(.secondary)
                            }
                        } icon: {
                            Image(systemName: "person")
                        }
                    }
                }
            }

            // 标签建议部分
            if !store.suggestions.isEmpty {
                Section("标签建议") {
                    ForEach(store.suggestions) { tag in
                        Button {
                            store.searchText = completedSearchText(with: tag.tagName)
                        } label: {
                        HStack {
                            Image(systemName: tag.isLocalMatch ? "checkmark.circle" : "magnifyingglass")
                                .foregroundColor(tag.isLocalMatch ? .accentColor : .secondary)
                                .font(.system(size: 14))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(tag.tagName)
                                    .foregroundColor(.primary)
                                if let translated = tag.displayTranslation {
                                    Text(translated)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                if let alias = tag.matchedAlias {
                                    Text("匹配：\(alias)")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }

                            Spacer()

                            #if os(macOS)
                            // macOS 特有的补全图标
                            Image(systemName: "arrow.up.left")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            #endif
                        }
                    }
                    .contextMenu {
                        FavoriteTagContextMenuItem(
                            tagName: tag.tagName,
                            requestRemoval: { pendingFavoriteTagRemoval = $0 }
                        )

                        Button {
                            copyToClipboard(tag.tagName)
                        } label: {
                            Label("复制 tag", systemImage: "doc.on.doc")
                        }

                        Button {
                            editingTag = TagCustomizationTarget(
                                tagName: tag.tagName,
                                officialTranslation: tag.officialTranslation
                            )
                        } label: {
                            Label("编辑译名与别名", systemImage: "pencil")
                        }

                        if accountStore.isLoggedIn {
                            Button {
                                triggerHaptic()
                                addBlockedTag(tag.tagName, tag.displayTranslation)
                            } label: {
                                Label("屏蔽 tag", systemImage: "eye.slash")
                            }
                        }
                    }
                }
            }
        }
        }
        .favoriteTagRemovalConfirmation(pendingTag: $pendingFavoriteTagRemoval)
        .sheet(item: $editingTag) { target in
            NavigationStack {
                TagCustomizationEditor(
                    tagName: target.tagName,
                    officialTranslation: target.officialTranslation
                )
            }
        }
    }

    private func completedSearchText(with tagName: String) -> String {
        TagQueryResolver.completedSearchText(
            currentInput: store.searchText,
            suggestion: tagName
        )
    }
}
