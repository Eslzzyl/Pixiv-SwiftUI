import SwiftUI
import os.log

struct UserDetailView: View {
    let userId: String
    @State private var store: UserDetailStore
    @State private var selectedTab: Int = 0
    @Environment(UserSettingStore.self) var userSettingStore
    @Environment(AccountStore.self) var accountStore
    @Environment(ToastPresenter.self) var toast
    @State private var isFollowLoading = false
    @State private var isFollowed: Bool = false
    @State private var followFeedbackTrigger = 0
    @State private var isBlockTriggered: Bool = false
    @Environment(\.dismiss) private var dismiss

    private var skeletonItemCount: Int {
        #if os(macOS)
        12
        #else
        6
        #endif
    }

    init(userId: String) {
        self.userId = userId
        self._store = State(initialValue: UserDetailStore(userId: userId))
    }

    var body: some View {
        GeometryReader { proxy in
            let viewportWidth = max(proxy.size.width, 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let detail = store.userDetail {
                        UserDetailHeaderView(
                            detail: detail,
                            isFollowed: $isFollowed,
                            followFeedbackTrigger: followFeedbackTrigger,
                            onFollowTapped: {
                                Task {
                                    await toggleFollow()
                                }
                            },
                            onFollowPublic: {
                                Task {
                                    await followUser(isPrivate: false)
                                }
                            },
                            onFollowPrivate: {
                                Task {
                                    await followUser(isPrivate: true)
                                }
                            },
                            onUnfollow: {
                                Task {
                                    await unfollowUser()
                                }
                            }
                        )

                        // Tab Bar
                        Picker("", selection: $selectedTab) {
                            Text(String(localized: "插画")).tag(0)
                            Text(String(localized: "漫画")).tag(1)
                            Text(String(localized: "小说")).tag(2)
                            Text(String(localized: "收藏")).tag(3)
                            Text(String(localized: "用户信息")).tag(4)
                        }
                        .pickerStyle(.segmented)
                        .padding()
                        .frame(maxWidth: .infinity)

                        switch selectedTab {
                        case 0:
                            UserIllustFeed(illusts: store.illusts, pager: store.illustPager, width: viewportWidth,
                                emptyTitle: String(localized: "暂无插画作品"), emptyDescription: String(localized: "该作者还没有发布插画"),
                                context: { userSettingStore.filterIllusts(store.illusts) },
                                load: { await store.loadMoreIllusts(manual: $0) })
                        case 1:
                            UserIllustFeed(illusts: store.mangas, pager: store.mangaPager, width: viewportWidth,
                                emptyTitle: String(localized: "暂无漫画作品"), emptyDescription: String(localized: "该作者还没有发布漫画"),
                                context: { userSettingStore.filterIllusts(store.mangas) },
                                load: { await store.loadMoreMangas(manual: $0) })
                        case 2:
                            NovelWaterfallView(novels: store.novels, pager: store.novelPager,
                                load: { await store.loadMoreNovels(manual: $0) })
                        case 3:
                            UserIllustFeed(illusts: store.bookmarks, pager: store.bookmarkPager, width: viewportWidth,
                                emptyTitle: String(localized: "暂无收藏"), emptyDescription: String(localized: "该用户还没有收藏任何作品"),
                                context: { userSettingStore.filterIllusts(store.bookmarks) },
                                onBookmarkChanged: userId == accountStore.currentUserId ? { changed in
                                    if !changed.isBookmarked { store.removeBookmark(illustId: changed.id) }
                                } : nil,
                                load: { await store.loadMoreBookmarks(manual: $0) })
                        case 4:
                            UserProfileInfoView(profile: detail.profile, workspace: detail.workspace)
                        default:
                            EmptyView()
                        }
                    } else if store.isLoadingDetail {
                        SkeletonUserDetailHeader(
                            columnCount: 2,
                            itemCount: skeletonItemCount
                        )
                        .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                    } else if let error = store.error {
                        ErrorStateView(message: error.localizedDescription, retryAction: {
                            Task {
                                await store.fetchAll()
                            }
                        })
                        .frame(maxWidth: .infinity, minHeight: 200)
                    }
                }
                #if canImport(UIKit)
                .frame(width: viewportWidth, alignment: .topLeading)
                #endif
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .feedRefreshable { await store.refresh() }
            .illustDetailNavigationSourceScope()
            .onReceive(NotificationCenter.default.publisher(for: .refreshCurrentPage)) { _ in
                Task {
                    await store.refresh()
                }
            }
        }
        .navigationTitle(store.userDetail?.user.name ?? "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(macOS)
            ToolbarItem {
                RefreshButton(refreshAction: { await store.refresh() })
            }
            #endif
            ToolbarItem(placement: .primaryAction) {
                if let detail = store.userDetail {
                Menu {
                    Button(action: { copyToClipboard(String(detail.user.id)) }) {
                        Label(String(localized: "复制 ID"), systemImage: "doc.on.doc")
                    }

                        if let shareURL = URL(string: "https://www.pixiv.net/users/\(userId)") {
                            ShareLink(item: shareURL) {
                                Label(String(localized: "分享"), systemImage: "square.and.arrow.up")
                            }
                        }

                        Button(action: {
                            Task {
                                await toggleFollow()
                            }
                        }) {
                            Label(
                                isFollowed ? String(localized: "取消关注") : String(localized: "关注"),
                                systemImage: isFollowed ? "heart.slash.fill" : "heart.fill"
                            )
                        }

                        Divider()

                        Button(role: .destructive, action: {
                            isBlockTriggered = true
                            if let detail = store.userDetail {
                                try? userSettingStore.addBlockedUserWithInfo(
                                    String(detail.user.id),
                                    name: detail.user.name,
                                    account: detail.user.account,
                                    avatarUrl: detail.user.profileImageUrls.medium
                                )
                            }
                            toast.show(String(localized: "已屏蔽作者"))
                            dismiss()
                        }) {
                            Label(String(localized: "屏蔽此作者"), systemImage: "eye.slash")
                        }
                        .sensoryFeedback(.impact(weight: .medium), trigger: isBlockTriggered)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuIndicator(.hidden)
                }
            }
        }
        .task {
            if store.userDetail == nil {
                await store.fetchAll()
            }
            if let detail = store.userDetail {
                isFollowed = detail.user.isFollowed
            }
        }
        .onChange(of: accountStore.accountGeneration) { _, _ in
            isFollowed = false
        }
        .onChange(of: store.userDetail?.user.isFollowed) { _, newValue in
            if let newValue {
                isFollowed = newValue
            }
        }
    }

    private func toggleFollow() async {
        guard store.userDetail != nil else { return }
        let requestGeneration = accountStore.accountGeneration
        let requestUserId = accountStore.currentUserId

        isFollowLoading = true
        defer { isFollowLoading = false }

        do {
            if isFollowed {
                try await PixivAPI.shared.userAPI.unfollowUser(userId: userId)
                guard accountStore.isCurrentAccount(generation: requestGeneration, userId: requestUserId) else { return }
                isFollowed = false
                store.userDetail?.user.isFollowed = false
            } else {
                let isPrivate = userSettingStore.userSetting.defaultPrivateLike
                try await PixivAPI.shared.userAPI.followUser(userId: userId, restrict: isPrivate ? "private" : "public")
                guard accountStore.isCurrentAccount(generation: requestGeneration, userId: requestUserId) else { return }
                isFollowed = true
                store.userDetail?.user.isFollowed = true
            }
            followFeedbackTrigger &+= 1
        } catch {
            AppLog.user.error("Follow toggle failed: \(error)")
        }
    }

    private func followUser(isPrivate: Bool) async {
        guard store.userDetail != nil else { return }
        let requestGeneration = accountStore.accountGeneration
        let requestUserId = accountStore.currentUserId

        isFollowLoading = true
        defer { isFollowLoading = false }

        do {
            try await PixivAPI.shared.userAPI.followUser(userId: userId, restrict: isPrivate ? "private" : "public")
            guard accountStore.isCurrentAccount(generation: requestGeneration, userId: requestUserId) else { return }
            if !isFollowed { followFeedbackTrigger &+= 1 }
            isFollowed = true
            store.userDetail?.user.isFollowed = true
        } catch {
            AppLog.user.error("Follow user failed: \(error)")
        }
    }

    private func unfollowUser() async {
        guard store.userDetail != nil else { return }
        let requestGeneration = accountStore.accountGeneration
        let requestUserId = accountStore.currentUserId

        isFollowLoading = true
        defer { isFollowLoading = false }

        do {
            try await PixivAPI.shared.userAPI.unfollowUser(userId: userId)
            guard accountStore.isCurrentAccount(generation: requestGeneration, userId: requestUserId) else { return }
            if isFollowed { followFeedbackTrigger &+= 1 }
            isFollowed = false
            store.userDetail?.user.isFollowed = false
        } catch {
            AppLog.user.error("Unfollow user failed: \(error)")
        }
    }

    private func copyToClipboard(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #else
        let pasteBoard = NSPasteboard.general
        pasteBoard.clearContents()
        pasteBoard.setString(text, forType: .string)
        #endif
        toast.show(String(localized: "已复制"))
    }

}

struct UserDetailHeaderView: View {
    let detail: UserDetailResponse
    @Binding var isFollowed: Bool
    let followFeedbackTrigger: Int
    let onFollowTapped: () -> Void
    let onFollowPublic: () -> Void
    let onFollowPrivate: () -> Void
    let onUnfollow: () -> Void
    @Environment(ThemeManager.self) var themeManager

    private var hasBackground: Bool {
        detail.profile.backgroundImageUrl != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // 背景图（仅在有图时显示）
            if let bgUrl = detail.profile.backgroundImageUrl {
                CachedAsyncImage(urlString: bgUrl, expiration: DefaultCacheExpiration.userHeader)
                    .frame(maxWidth: .infinity)
                    .frame(height: 200)
                    .clipped()
            } else {
                Color.clear
                    .frame(height: 16)
            }

            HStack(alignment: .bottom, spacing: 16) {
                // 头像
                if let avatarUrl = detail.user.profileImageUrls.medium {
                    AnimatedAvatarImage(urlString: avatarUrl, size: 80, expiration: DefaultCacheExpiration.userAvatar)
                        .shadow(radius: 4)
                        .offset(y: hasBackground ? -40 : 0)
                        .padding(.bottom, hasBackground ? -40 : 0)
                }

                Spacer()

                // 关注按钮
                Button(action: onFollowTapped) {
                    Text(isFollowed ? String(localized: "取消关注") : String(localized: "关注"))
                        .font(.subheadline)
                        .fontWeight(.bold)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                        .frame(minWidth: 80)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .buttonStyle(GlassButtonStyle(color: isFollowed ? nil : themeManager.currentColor))
                .padding(.bottom, 8)
                .sensoryFeedback(.impact(weight: .medium), trigger: followFeedbackTrigger)
                .contextMenu {
                    if isFollowed {
                        Button(role: .destructive, action: onUnfollow) {
                            Label(String(localized: "取消关注"), systemImage: "xmark.circle")
                        }
                    } else {
                        Button(action: onFollowPublic) {
                            Label(String(localized: "公开关注"), systemImage: "person.badge.plus")
                        }
                        Button(action: onFollowPrivate) {
                            Label(String(localized: "私密关注"), systemImage: "person.badge.plus.fill")
                        }
                    }
                }
            }
            .padding(.horizontal)

            VStack(alignment: .leading, spacing: 8) {
                // 昵称
                Text(detail.user.name)
                    .font(.title2)
                    .fontWeight(.bold)
                    .fixedSize(horizontal: false, vertical: true)

                // 关注数
                HStack {
                    Text(String(localized: "已关注"))
                        .foregroundColor(.secondary)
                    Text("\(detail.profile.totalFollowUsers)")
                        .fontWeight(.bold)
                    Text(String(localized: "名用户"))
                        .foregroundColor(.secondary)
                }
                .font(.subheadline)

                // 简介
                if !detail.user.comment.isEmpty {
                    TranslatableText(text: detail.user.comment, font: .body)
                        .padding(.top, 4)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal)
        }
    }
}

struct UserProfileInfoView: View {
    let profile: UserDetailProfile
    let workspace: UserDetailWorkspace

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Group {
                InfoRow(label: String(localized: "类型"), value: profile.gender)
                InfoRow(label: String(localized: "版本"), value: profile.birth)
                InfoRow(label: String(localized: "平台"), value: profile.region)
                InfoRow(label: String(localized: "应用名称"), value: profile.job)
                if let twitter = profile.twitterUrl {
                    InfoRow(label: "Twitter", value: twitter)
                }
                if let webpage = profile.webpage {
                    InfoRow(label: String(localized: "链接"), value: webpage)
                }
            }

            Divider()

            Text(String(localized: "工作环境"))
                .font(.headline)
                .padding(.top)

            Group {
                InfoRow(label: String(localized: "库"), value: workspace.pc)
                InfoRow(label: String(localized: "显示模式"), value: workspace.monitor)
                InfoRow(label: String(localized: "模型"), value: workspace.tool)
                InfoRow(label: String(localized: "API Key"), value: workspace.scanner)
                InfoRow(label: String(localized: "AppID"), value: workspace.tablet)
                InfoRow(label: String(localized: "Base URL"), value: workspace.mouse)
                InfoRow(label: String(localized: "Build"), value: workspace.printer)
                InfoRow(label: String(localized: "排版"), value: workspace.desktop)
                InfoRow(label: String(localized: "首行缩进"), value: workspace.music)
                InfoRow(label: String(localized: "边距"), value: workspace.desk)
                InfoRow(label: String(localized: "字号"), value: workspace.chair)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        if !value.isEmpty {
            HStack(alignment: .top) {
                Text(label)
                    .foregroundColor(.secondary)
                    .frame(width: 80, alignment: .leading)
                Text(value)
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct UserIllustFeed: View {
    let illusts: [Illusts]
    let pager: FeedPagination<String>
    let width: CGFloat
    let emptyTitle: String
    let emptyDescription: String
    let context: @MainActor () -> [Illusts]
    var onBookmarkChanged: ((Illusts) -> Void)?
    let load: @MainActor (Bool) async -> Void
    @Environment(UserSettingStore.self) private var settings
    @State private var filtered: [Illusts] = []

    private func updateFiltered() { filtered = settings.filterIllusts(illusts) }

    var body: some View {
        let metrics = GridMetrics(containerWidth: width, userSetting: settings.userSetting)
        VStack(spacing: 12) {
            if pager.isLoading && illusts.isEmpty {
                SkeletonIllustWaterfallGrid(columnCount: metrics.columnCount, itemCount: 6, width: metrics.contentWidth)
                    .padding(.horizontal, metrics.horizontalInset)
            } else if illusts.isEmpty && pager.next == nil && pager.error == nil {
                VStack(spacing: 12) {
                    Text(emptyTitle).font(.headline).foregroundColor(.secondary)
                    Text(emptyDescription).font(.caption).foregroundColor(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 200).padding()
            } else if filtered.isEmpty && !illusts.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "eye.slash").font(.system(size: 48)).foregroundColor(.secondary)
                    Text(String(localized: "已根据您的设置过滤掉所有插画")).font(.headline).foregroundColor(.secondary)
                    Text(String(localized: "尝试调整过滤设置以查看更多内容")).font(.caption).foregroundColor(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 200).padding()
            } else {
                IllustFeedGrid(items: filtered, metrics: metrics, contextProvider: context,
                    hasMore: { pager.next != nil }, loadMore: { await load(false) },
                    shouldBlur: { settings.userSetting.shouldBlurIllust($0) }, onBookmarkChanged: onBookmarkChanged)
            }
            FeedFooter(pager: pager, count: filtered.count, load: load)
        }
        .onAppear(perform: updateFiltered)
        .onChange(of: illusts) { _, _ in updateFiltered() }
        .onFilterSettingsChange(from: settings, perform: updateFiltered)
    }
}

#Preview {
    NavigationStack {
        UserDetailView(userId: "11")
    }
}
