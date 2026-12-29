import SwiftUI
import Kingfisher

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct IllustDetailView: View {
    @Environment(UserSettingStore.self) var userSettingStore
    @Environment(AccountStore.self) var accountStore
    @Environment(IllustStore.self) private var illustStore
    @Environment(ToastPresenter.self) var toast
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pixivNavigationRouter) private var navigationRouter
    let illust: Illusts
    let previewImage: KFCrossPlatformImage?
    @Binding var currentPage: Int
    let containerWidth: CGFloat?
    let viewModel: IllustDetailViewModel?
    @Binding var showPagesWaterfall: Bool
    private var isCurrent: Bool { viewModel != nil }
    @State private var isCommentsPanelPresented = false
    @State private var isDetailVisible = false
    @State private var isFullscreen = false
    #if os(iOS)
    @State private var sources = ViewerSources()
    @State private var isInitialFullscreenPresentationBlocked = true
    #endif
    @State private var showRelatedIllustDetail = false
    #if os(macOS)
    @State private var currentImageAspectRatio: CGFloat = 0
    @State private var scrollContentWidth: CGFloat = 0
    #endif
    @State private var showAuthView = false
    @State private var pendingSaveURL: URL?
    @Namespace private var animation
    @Environment(\.dismiss) private var dismiss

    private var allowsFullscreenPresentation: Bool {
        #if os(iOS)
        !isInitialFullscreenPresentationBlocked
        #else
        true
        #endif
    }

    private func markFavoriteReadIfVisible() {
        guard isDetailVisible,
              let loadedAccountID = viewModel?.loadedDetailAccountID,
              accountStore.isLoggedIn,
              loadedAccountID == accountStore.currentUserId else { return }
        do {
            try FavoriteTagsStore.shared.markRead(
                illustIDs: [illust.id],
                accountID: loadedAccountID
            )
        } catch {
            toast.show(error.localizedDescription)
        }
    }

    var body: some View {
        ZStack {
            Group {
                #if os(macOS)
                GeometryReader { proxy in
                    let contentWidth = max(1, scrollContentWidth > 0 ? scrollContentWidth : proxy.size.width)
                    let isStripMode = userSettingStore.userSetting.multiPageBrowseMode == 1

                    ScrollViewReader { scrollProxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                Color.clear.frame(height: 0)
                                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                                        if width > 0 { scrollContentWidth = width }
                                    }
                                IllustDetailImageSection(
                                    illust: illust,
                                    previewImage: previewImage,
                                    userSettingStore: userSettingStore,
                                    isFullscreen: $isFullscreen,
                                    animation: animation,
                                    currentPage: $currentPage,
                                    isCurrent: isCurrent,
                                    containerWidth: contentWidth,
                                    minContainerHeight: isStripMode ? nil : proxy.size.height * 0.6,
                                    currentAspectRatio: $currentImageAspectRatio,
                                    disableAspectRatioAnimation: true,
                                    ugoiraStore: viewModel?.ugoiraStore,
                                    allowsFullscreenPresentation: allowsFullscreenPresentation
                                )

                                if let viewModel {
                                    relatedSection(for: viewModel, width: contentWidth)
                                }
                            }
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .top)
                        }
                        .illustDetailNavigationSourceScope()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onChange(of: showPagesWaterfall) { _, isPresented in
                            if !isPresented && isStripMode {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    scrollProxy.scrollTo("illust-strip-page-\(currentPage)", anchor: .top)
                                }
                            }
                        }
                    }
                }
                #else
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            IllustDetailImageSection(
                                illust: illust,
                                previewImage: previewImage,
                                userSettingStore: userSettingStore,
                                isFullscreen: $isFullscreen,
                                animation: animation,
                                currentPage: $currentPage,
                                isCurrent: isCurrent,
                                containerWidth: containerWidth,
                                disableAspectRatioAnimation: isFullscreen || showPagesWaterfall,
                                ugoiraStore: viewModel?.ugoiraStore,
                                allowsFullscreenPresentation: allowsFullscreenPresentation,
                                sources: sources
                            )

                            if let viewModel {
                                detailInformation(for: viewModel)
                            } else {
                                swipeSummary
                            }
                        }
                    }
                    .illustDetailNavigationSourceScope()
                    .onChange(of: sources.coveredIndex) { previous, next in
                        guard previous != nil, let next,
                              userSettingStore.userSetting.multiPageBrowseMode == 1,
                              sources.source(for: next) == nil else { return }
                        scrollProxy.scrollTo("illust-strip-page-\(next)", anchor: .top)
                    }
                    .onChange(of: currentPage) { _, page in
                        guard showPagesWaterfall,
                              userSettingStore.userSetting.multiPageBrowseMode == 1 else { return }
                        scrollProxy.scrollTo("illust-strip-page-\(page)", anchor: .top)
                    }
                }
                #endif
            }
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if os(iOS)
            .sheet(isPresented: $isCommentsPanelPresented) {
                IllustCommentsPanelView(
                    illust: illust,
                    isPresented: $isCommentsPanelPresented,
                    onUserTapped: { userId in
                        isCommentsPanelPresented = false
                        navigationRouter?.push(.user(id: userId))
                    }
                )
            }
            #endif
            .task(id: isCurrent) {
                guard let viewModel else { return }
                viewModel.showToast = { toast.show($0) }
                viewModel.fetchDetailIfNeeded()
                if viewModel.isUgoira && viewModel.ugoiraStore == nil {
                    viewModel.ugoiraStore = UgoiraStore(illustId: illust.id, expiration: .hours(1))
                }
                try? illustStore.recordGlance(illust.id, illust: illust)
            }
            .onAppear {
                isDetailVisible = true
                markFavoriteReadIfVisible()
            }
            .onDisappear {
                isDetailVisible = false
            }
            .onChange(of: viewModel?.loadedDetailAccountID) { _, _ in
                markFavoriteReadIfVisible()
            }
            .onChange(of: illust.id) { _, _ in
                markFavoriteReadIfVisible()
            }
            .onChange(of: currentPage) { _, newPage in
                viewModel?.preloadDetailPages(around: newPage)
            }
            #if os(iOS)
            .background {
                if showPagesWaterfall {
                    IllustPagesPresenter(
                        illust: illust,
                        currentPage: $currentPage,
                        isPresented: $showPagesWaterfall,
                        detailSources: sources
                    )
                }
            }
            .toolbar {
                if let vm = viewModel {
                    if vm.isMultiPage && !vm.isUgoira && !illust.metaPages.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {
                                showPagesWaterfall = true
                            } label: {
                                Image(systemName: "square.grid.2x2")
                            }
                            .help(String(localized: "多页浏览"))
                        }

                        if #available(iOS 26.0, *) {
                            ToolbarSpacer(.fixed)
                        }
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        illustMenuButton(for: vm)
                    }
                }
            }
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(iOS)
        .background {
            if let viewModel {
                NavigationTransitionCompletionObserver {
                    isInitialFullscreenPresentationBlocked = false
                }
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)

                FullscreenImageView(
                    pages: { makeFullscreenPages(for: viewModel) },
                    currentPage: $currentPage,
                    isPresented: $isFullscreen,
                    sources: sources,
                    ugoiraStore: viewModel.ugoiraStore
                )
                .transaction { transaction in
                    transaction.disablesAnimations = true
                }
            }
        }
        #endif
        .environment(\.openURL, OpenURLAction { url in
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                if url.scheme == "pixiv" {
                    let pathId = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if components.host == "illusts", let id = Int(pathId) {
                        navigationRouter?.push(.illustLoader(id: id))
                        return .handled
                    } else if components.host == "users" {
                        navigationRouter?.push(.user(id: pathId))
                        return .handled
                    } else if components.host == "novel" || components.host == "novels", let id = Int(pathId) {
                        navigationRouter?.push(.novelLoader(id: id))
                        return .handled
                    }
                } else if url.host?.contains("pixiv.net") == true {
                    // Simple handling for common pixiv web links
                    let pathComponents = components.path.split(separator: "/")
                    if pathComponents.count >= 2 {
                        if pathComponents[0] == "artworks", let id = Int(pathComponents[1]) {
                            navigationRouter?.push(.illustLoader(id: id))
                            return .handled
                        } else if pathComponents[0] == "users" {
                            navigationRouter?.push(.user(id: String(pathComponents[1])))
                            return .handled
                        }
                    }
                    if components.path.contains("novel/show.php"),
                       let idStr = components.queryItems?.first(where: { $0.name == "id" })?.value,
                       let id = Int(idStr) {
                        navigationRouter?.push(.novelLoader(id: id))
                        return .handled
                    }
                }
            }
            return .systemAction
        })
    }

    private func relatedSection(for model: IllustDetailViewModel, width: CGFloat) -> some View {
        IllustDetailRelatedSection(isLoggedIn: model.isLoggedIn, store: model.relatedStore, width: width)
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

#if os(iOS)
private struct NavigationTransitionCompletionObserver: UIViewControllerRepresentable {
    let onCompletion: () -> Void

    func makeUIViewController(context: Context) -> NavigationTransitionObserverController {
        NavigationTransitionObserverController(onCompletion: onCompletion)
    }

    func updateUIViewController(_ uiViewController: NavigationTransitionObserverController, context: Context) {
        uiViewController.onCompletion = onCompletion
    }
}

private final class NavigationTransitionObserverController: UIViewController {
    var onCompletion: () -> Void
    private var hasCompletedInitialAppearance = false

    init(onCompletion: @escaping () -> Void) {
        self.onCompletion = onCompletion
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        guard !hasCompletedInitialAppearance, let transitionCoordinator else { return }
        transitionCoordinator.animate(alongsideTransition: nil) { [weak self] context in
            guard !context.isCancelled else { return }
            self?.completeInitialAppearance()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        completeInitialAppearance()
    }

    private func completeInitialAppearance() {
        guard !hasCompletedInitialAppearance else { return }
        hasCompletedInitialAppearance = true
        onCompletion()
    }
}
#endif

#if os(iOS)
private extension IllustDetailView {
    private func makeFullscreenPages(for vm: IllustDetailViewModel) -> [ViewerPage] {
        let quality = vm.isManga
            ? userSettingStore.userSetting.mangaQuality
            : userSettingStore.userSetting.zoomQuality

        if illust.metaPages.isEmpty {
            let imageURL = ImageURLHelper.getImageURL(from: illust, quality: quality, isPicture: !vm.isManga)
            return [
                ViewerPage(
                    index: 0,
                    imageURL: imageURL,
                    fallbackURLs: ImageQualityHelper.getLowerQualityURLs(
                        from: illust,
                        targetQuality: quality,
                        isManga: vm.isManga
                    ),
                    aspectRatio: sources.aspectRatio(for: 0) ?? illust.safeAspectRatio
                )
            ]
        }

        var pages: [ViewerPage] = []
        pages.reserveCapacity(illust.metaPages.count)
        for index in illust.metaPages.indices {
            guard let imageURL = ImageURLHelper.getPageImageURL(
                from: illust,
                page: index,
                quality: quality
            ), !imageURL.isEmpty else {
                continue
            }

            pages.append(
                ViewerPage(
                    index: index,
                    imageURL: imageURL,
                    fallbackURLs: ImageQualityHelper.getLowerQualityPageURLs(
                        from: illust,
                        targetQuality: quality,
                        page: index
                    ),
                    aspectRatio: sources.aspectRatio(for: index) ?? illust.safeAspectRatio
                )
            )
        }
        return pages
    }

    var swipeSummary: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(illust.title)
                .font(.title2.bold())
                .padding(.top, 2)
            Text(illust.user.name)
                .font(.headline)
                .padding(.leading, 60)
        }
        .padding()
        .frame(width: containerWidth, alignment: .leading)
    }

    func detailInformation(for model: IllustDetailViewModel) -> some View {
        @Bindable var vm = model
        return VStack(alignment: .leading, spacing: 0) {
            IllustDetailInfoSection(
                illust: illust,
                userSettingStore: userSettingStore,
                accountStore: accountStore,
                colorScheme: colorScheme,
                authorLatestIllusts: vm.authorLatestIllusts,
                isLoadingAuthorLatestIllusts: vm.isLoadingAuthorLatestIllusts,
                onFetchAuthorLatestIllusts: vm.fetchAuthorLatestIllustsIfNeeded,
                isFollowed: $vm.isFollowed,
                isBookmarked: $vm.isBookmarked,
                totalComments: $vm.totalComments,
                isBlockTriggered: $vm.isBlockTriggered,
                isCommentsPanelPresented: $isCommentsPanelPresented
            )
            .padding()
            .frame(width: containerWidth, alignment: .leading)

            relatedSection(for: vm, width: max(containerWidth ?? 1, 1))
        }
        .frame(width: containerWidth, alignment: .leading)
    }

    func illustMenuButton(for vm: IllustDetailViewModel) -> some View {
        Menu {
            Button(action: { copyToClipboard(String(illust.id)) }) {
                Label(String(localized: "复制 ID"), systemImage: "doc.on.doc")
            }

            if let shareURL = URL(string: "https://www.pixiv.net/artworks/\(illust.id)") {
                ShareLink(item: shareURL) {
                    Label(String(localized: "分享"), systemImage: "square.and.arrow.up")
                }
            }

            if vm.isLoggedIn {
                Button(action: {
                    if vm.isBookmarked {
                        vm.bookmarkIllust(forceUnbookmark: true)
                    } else {
                        vm.bookmarkIllust(isPrivate: userSettingStore.userSetting.defaultPrivateLike)
                    }
                }) {
                    Label(
                        vm.isBookmarked ? String(localized: "取消收藏") : String(localized: "收藏"),
                        systemImage: vm.isBookmarked ? (illust.bookmarkRestrict == "private" ? "heart.slash.fill" : "heart.fill") : "heart"
                    )
                }

                Divider()

                Button(action: {
                    Task {
                        await vm.saveIllust()
                    }
                }) {
                    Label(String(localized: "保存到相册"), systemImage: "photo.on.rectangle")
                }

                if userSettingStore.userSetting.illustDetailSaveSkipLongPress {
                    Button(action: {
                        Task {
                            await vm.saveIllust()
                        }
                    }) {
                        Label(String(localized: "快速保存"), systemImage: "bolt.fill")
                    }
                }

                Divider()

                Button(role: .destructive, action: {
                    vm.isBlockTriggered = true
                    try? userSettingStore.addBlockedIllustWithInfo(
                        illust.id,
                        title: illust.title,
                        authorId: illust.user.id.stringValue,
                        authorName: illust.user.name,
                        thumbnailUrl: illust.imageUrls.squareMedium
                    )
                    toast.show(String(localized: "已屏蔽作品"))
                    dismiss()
                }) {
                    Label(String(localized: "屏蔽此作品"), systemImage: "eye.slash")
                }
                .sensoryFeedback(.impact(weight: .medium), trigger: vm.isBlockTriggered)

                Button(role: .destructive, action: {
                    vm.isBlockTriggered = true
                    try? userSettingStore.addBlockedUserWithInfo(
                        illust.user.id.stringValue,
                        name: illust.user.name,
                        account: illust.user.account,
                        avatarUrl: illust.user.profileImageUrls?.medium
                    )
                    toast.show(String(localized: "已屏蔽作者"))
                    dismiss()
                }) {
                    Label(String(localized: "屏蔽此作者"), systemImage: "person.slash")
                }
                .sensoryFeedback(.impact(weight: .medium), trigger: vm.isBlockTriggered)

                if vm.isOwnIllust {
                    Divider()

                    Button(role: .destructive, action: {
                        vm.showDeleteConfirmation = true
                    }) {
                        Label(String(localized: "删除作品"), systemImage: "trash")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
    }
}
#endif
