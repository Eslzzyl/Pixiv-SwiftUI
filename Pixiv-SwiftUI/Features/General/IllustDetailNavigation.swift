import SwiftUI
import Combine
import Kingfisher
import UniformTypeIdentifiers

enum IllustDetailNavigationDirection {
    case previous
    case next

    static func committedSwipe(translation: CGFloat, velocity: CGFloat, pageWidth: CGFloat) -> Self? {
        let projected = translation + velocity * 0.12
        guard translation * projected >= 0,
              abs(translation) >= max(pageWidth * 0.25, 80)
                || abs(projected) >= max(pageWidth * 0.5, 160)
                || abs(velocity) >= 900 else { return nil }
        return projected < 0 ? .next : .previous
    }
}

#if os(iOS)
private struct IllustSwipeOffset: ViewModifier {
    @Binding var offset: CGFloat

    func body(content: Content) -> some View {
        content.offset(x: offset)
    }
}
#endif

typealias IllustDetailNavigationContextProvider = @MainActor () -> [Illusts]
typealias IllustDetailNavigationLoadMore = @MainActor () async -> Void
typealias IllustDetailNavigationLoadingState = @MainActor () -> Bool

@MainActor
final class IllustDetailNavigationSession: Hashable {
    let id = UUID()
    private let selectedIllust: Illusts
    private let contextSnapshot: [Illusts]
    let contextProvider: IllustDetailNavigationContextProvider?
    let hasMore: IllustDetailNavigationLoadingState?
    let loadMore: IllustDetailNavigationLoadMore?
    let onDemand: IllustDetailOnDemandSource?

    private var cachedContext: IllustDetailNavigationContext?

    var initialContext: IllustDetailNavigationContext {
        if let cachedContext { return cachedContext }
        let context: IllustDetailNavigationContext
        if let onDemand {
            context = IllustDetailNavigationContext(ids: onDemand.artworkIDs(), selectedID: selectedIllust.id)
        } else {
            context = IllustDetailNavigationContext(contextProvider?() ?? contextSnapshot, selected: selectedIllust)
        }
        cachedContext = context
        return context
    }

    func releaseContext() {
        cachedContext = nil
    }

    init(
        selectedIllust: Illusts,
        context: [Illusts],
        contextProvider: IllustDetailNavigationContextProvider? = nil,
        hasMore: IllustDetailNavigationLoadingState? = nil,
        loadMore: IllustDetailNavigationLoadMore? = nil,
        onDemand: IllustDetailOnDemandSource? = nil
    ) {
        self.selectedIllust = selectedIllust
        self.contextSnapshot = contextProvider == nil ? context : []
        self.contextProvider = contextProvider
        self.hasMore = hasMore
        self.loadMore = loadMore
        self.onDemand = onDemand
    }

    static func == (lhs: IllustDetailNavigationSession, rhs: IllustDetailNavigationSession) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

@MainActor @Observable
final class IllustDetailNavigationPreview {
    var image: KFCrossPlatformImage?
}

struct IllustDetailNavigationTarget: Hashable {
    let illust: Illusts
    let session: IllustDetailNavigationSession
    let preview: IllustDetailNavigationPreview?

    init(
        illust: Illusts,
        context: [Illusts] = [],
        contextProvider: IllustDetailNavigationContextProvider? = nil,
        hasMore: IllustDetailNavigationLoadingState? = nil,
        loadMore: IllustDetailNavigationLoadMore? = nil,
        preview: IllustDetailNavigationPreview? = nil
    ) {
        self.illust = illust
        self.preview = preview
        self.session = IllustDetailNavigationSession(
            selectedIllust: illust,
            context: context,
            contextProvider: contextProvider,
            hasMore: hasMore,
            loadMore: loadMore
        )
    }

    init(illust: Illusts, onDemand: IllustDetailOnDemandSource, preview: IllustDetailNavigationPreview?) {
        self.illust = illust
        self.preview = preview
        session = IllustDetailNavigationSession(selectedIllust: illust, context: [], onDemand: onDemand)
    }

    static func == (lhs: IllustDetailNavigationTarget, rhs: IllustDetailNavigationTarget) -> Bool {
        lhs.illust.id == rhs.illust.id && lhs.session == rhs.session
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(illust.id)
        hasher.combine(session)
    }
}

@MainActor
final class IllustDetailNavigationSessionStore {
    static let shared = IllustDetailNavigationSessionStore()

    func makeRoute(
        illust: Illusts,
        context: [Illusts],
        contextProvider: IllustDetailNavigationContextProvider? = nil,
        hasMore: IllustDetailNavigationLoadingState? = nil,
        loadMore: IllustDetailNavigationLoadMore? = nil
    ) -> PixivNavigationRoute {
        let target = IllustDetailNavigationTarget(
            illust: illust,
            context: context,
            contextProvider: contextProvider,
            hasMore: hasMore,
            loadMore: loadMore
        )
        return .illust(
            target: target,
            transitionNamespace: nil,
            transitionSource: nil
        )
    }
}

#Preview("插画详情导航") {
    let illust = Illusts(
        id: 123,
        title: "示例插画",
        type: "illust",
        imageUrls: ImageUrls(squareMedium: "", medium: "", large: ""),
        caption: "",
        restrict: 0,
        user: User(id: .string("1"), name: "示例用户", account: "preview"),
        tags: [],
        tools: [],
        createDate: "",
        pageCount: 1,
        width: 900,
        height: 1200,
        sanityLevel: 2,
        xRestrict: 0,
        metaSinglePage: nil,
        metaPages: [],
        totalView: 0,
        totalBookmarks: 0,
        isBookmarked: false,
        bookmarkRestrict: nil,
        visible: true,
        isMuted: false,
        illustAIType: 0
    )

    NavigationStack {
        IllustDetailNavigationLink(illust: illust, context: [illust]) {
            Text(illust.title)
        }
    }
}

@MainActor
private final class IllustDetailNavigationTargetHolder: ObservableObject {
    let target: IllustDetailNavigationTarget

    init(target: IllustDetailNavigationTarget) {
        self.target = target
    }
}

struct IllustDetailNavigationLink<Label: View>: View {
    @StateObject private var targetHolder: IllustDetailNavigationTargetHolder
    private let label: () -> Label
    @Environment(\.illustDetailTransitionSource) private var transitionSource
    private var target: IllustDetailNavigationTarget {
        targetHolder.target
    }
    @Namespace private var transitionNamespace

    init(
        illust: Illusts,
        context: [Illusts],
        contextProvider: IllustDetailNavigationContextProvider? = nil,
        hasMore: IllustDetailNavigationLoadingState? = nil,
        loadMore: IllustDetailNavigationLoadMore? = nil,
        preview: IllustDetailNavigationPreview? = nil,
        @ViewBuilder label: @escaping () -> Label
    ) {
        _targetHolder = StateObject(wrappedValue: IllustDetailNavigationTargetHolder(
            target: IllustDetailNavigationTarget(
                illust: illust,
                context: context,
                contextProvider: contextProvider,
                hasMore: hasMore,
                loadMore: loadMore,
                preview: preview
            )
        ))
        self.label = label
    }

    var body: some View {
        NavigationLink(
            value: PixivNavigationRoute.illust(
                target: target,
                transitionNamespace: activeTransitionNamespace,
                transitionSource: activeTransitionSource
            )
        ) {
            label()
                .pixivDetailTransitionSource(sourceID: scrollID, namespace: activeTransitionNamespace)
        }
        .id(scrollID)
        .onAppear { target.session.releaseContext() }
    }

    private var activeTransitionSource: IllustDetailTransitionSource? {
        #if os(iOS)
        transitionSource
        #else
        nil
        #endif
    }

    private var activeTransitionNamespace: Namespace.ID {
        activeTransitionSource?.namespace ?? transitionNamespace
    }

    private var scrollID: AnyHashable {
        activeTransitionSource?.sourceID(for: target.illust.id) ?? AnyHashable(target.illust.id)
    }
}

struct IllustDetailBrowserView: View {
    @State private var context: IllustDetailNavigationItems
    @State private var currentContextIndex: Int
    @State private var resolvedArtworks: [Int: Illusts]
    @State private var failedNeighbors = Set<Int>()
    @State private var neighborRetries: [Int: Int] = [:]
    private let onDemand: IllustDetailOnDemandSource?
    private let contextProvider: IllustDetailNavigationContextProvider?
    private let hasMore: IllustDetailNavigationLoadingState?
    private let loadMore: IllustDetailNavigationLoadMore?
    @Environment(UserSettingStore.self) private var userSettingStore
    @Environment(AccountStore.self) private var accountStore
    @Environment(ToastPresenter.self) private var toast
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pixivNavigationRouter) private var navigationRouter
    @Environment(\.dismiss) private var dismiss
    @State private var currentIllustID: Int
    @State private var currentDetailViewModel: IllustDetailViewModel
    @State private var isInspectorPresented = true
    @State private var showPagesWaterfall = false
    @State private var isLoadingMore = false
    @State private var loadMoreRequestID = 0
    @State private var pendingNavigationDirection: IllustDetailNavigationDirection?
    @State private var horizontalDragOffset: CGFloat = 0
    @State private var horizontalNeighbor: IllustDetailNavigationDirection?
    @State private var isHorizontalGestureActive = false
    @State private var horizontalTransitionToken = 0
    @State private var horizontalTransitionSourceID: Int?
    @State private var horizontalTransitionDestinationID: Int?
    @State private var currentDetailSubpage: Int = 0
    #if os(iOS)
    @State private var pageRegion = IllustPageRegion()
    #endif
    private let transitionNamespace: Namespace.ID?
    private let transitionSource: IllustDetailTransitionSource?
    private let initialPreview: (illustID: Int, image: KFCrossPlatformImage)?

    private let preloadThreshold = 2

    init(illust: Illusts, context: [Illusts] = []) {
        let target = IllustDetailNavigationTarget(illust: illust, context: context)
        self.init(target: target)
    }

    init(
        target: IllustDetailNavigationTarget,
        contextProvider: IllustDetailNavigationContextProvider? = nil,
        hasMore: IllustDetailNavigationLoadingState? = nil,
        loadMore: IllustDetailNavigationLoadMore? = nil,
        transitionNamespace: Namespace.ID? = nil,
        transitionSource: IllustDetailTransitionSource? = nil
    ) {
        let session = target.session
        let initialContext = session.initialContext
        _context = State(initialValue: initialContext.items)
        _currentContextIndex = State(initialValue: initialContext.selectedIndex)
        self.contextProvider = contextProvider ?? session.contextProvider
        self.hasMore = hasMore ?? session.hasMore
        self.loadMore = loadMore ?? session.loadMore
        onDemand = session.onDemand
        _resolvedArtworks = State(initialValue: session.onDemand == nil ? [:] : [target.illust.id: target.illust])
        self.transitionNamespace = transitionNamespace
        self.transitionSource = transitionSource
        initialPreview = (target.preview?.image).map { (illustID: target.illust.id, image: $0) }
        _currentIllustID = State(initialValue: target.illust.id)
        _currentDetailViewModel = State(initialValue: IllustDetailViewModel(
            illust: target.illust, hasLoadedDetail: session.onDemand != nil
        ))
    }

    private var currentIndex: Int? {
        guard context.indices.contains(currentContextIndex),
              context[currentContextIndex].id == currentIllustID else { return nil }
        return currentContextIndex
    }

    private var currentIllust: Illusts? {
        guard let currentIndex else { return nil }
        return artwork(at: currentIndex)
    }

    private func artwork(at index: Int) -> Illusts? {
        let entry = context[index]
        return entry.artwork ?? resolvedArtworks[entry.id]
    }

    private func neighborIndex(for direction: IllustDetailNavigationDirection) -> Int? {
        guard let currentIndex else { return nil }
        let index = direction == .next ? currentIndex + 1 : currentIndex - 1
        return context.indices.contains(index) ? index : nil
    }

    private var currentIllustTotalPages: Int {
        guard let currentIllust else { return 1 }
        return max(currentIllust.pageCount, currentIllust.metaPages.count, 1)
    }

    private var isCurrentIllustMultiPage: Bool {
        let isStripMode = userSettingStore.userSetting.multiPageBrowseMode == 1
        return currentIllustTotalPages > 1 && !isStripMode
    }

    private var isCurrentIllustFirstPage: Bool {
        currentDetailSubpage <= 0
    }

    private var isCurrentIllustLastPage: Bool {
        currentDetailSubpage >= currentIllustTotalPages - 1
    }

    private var canLoadMore: Bool {
        onDemand?.hasMore() ?? hasMore?() ?? false
    }

    #if os(macOS)
    private var canNavigateNextByKeyboard: Bool {
        neighborIndex(for: .next) != nil || canLoadMore
    }

    private var macOSIllustNavigationShortcuts: some View {
        HStack(spacing: 0) {
            Button("上一幅") {
                navigate(.previous)
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)
            .disabled(neighborIndex(for: .previous) == nil)

            Button("下一幅") {
                navigate(.next)
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)
            .disabled(!canNavigateNextByKeyboard)
        }
        .frame(width: 1, height: 1)
        .opacity(0)
        .accessibilityHidden(true)
    }
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            GeometryReader { proxy in
                browserBody(width: max(proxy.size.width, 1))
            }
            #else
            browserBody(width: 1)
            #endif
        }
        .pixivDetailTransition(
            sourceID: transitionSource?.sourceID(for: currentIllustID) ?? AnyHashable(currentIllustID),
            namespace: transitionNamespace
        )
        .onChange(of: contextProvider?(), initial: true) { _, latest in
            synchronizeContext(with: latest)
            requestMoreIfNeeded()
        }
        .onChange(of: onDemand?.artworkIDs(), initial: true) { _, ids in
            if let ids { synchronizeContext(withIDs: ids) }
        }
    }

    private func browserBody(width: CGFloat) -> some View {
        let previous = neighborRequest(for: .previous)
        let next = neighborRequest(for: .next)
        return browserContent(width: width)
            #if os(macOS)
            .background {
                macOSIllustNavigationShortcuts
            }
            #endif
            #if os(iOS)
            .background {
                IllustDetailRegionSwipeView(
                    fallbackAspectRatio: currentIllust?.safeAspectRatio ?? 1,
                    isMultiPage: isCurrentIllustMultiPage,
                    isFirstPage: isCurrentIllustFirstPage,
                    isLastPage: isCurrentIllustLastPage,
                    onChanged: handleHorizontalDragChanged,
                    onEnded: { translation, velocity in
                        handleHorizontalDragEnded(
                            translation: translation,
                            velocity: velocity,
                            pageWidth: width
                        )
                    },
                    onCancelled: resetHorizontalDrag
                )
            }
            .environment(\.illustPageRegion, pageRegion)
            #endif
            .overlay(alignment: .bottom) {
                loadingIndicator
            }
            .navigationTitle(currentIllust?.title ?? "")
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if os(iOS)
            .onAppear {
                prefetchAdjacentDetailPreviews()
            }
            #endif
            .onChange(of: currentIllustID) { _, currentIllustID in
                prepareReturnSource(for: currentIllustID)
                requestMoreIfNeeded()
                #if os(iOS)
                prefetchAdjacentDetailPreviews()
                #endif
                isInspectorPresented = true
            }
            .task(id: loadMoreRequestID) {
                guard isLoadingMore else { return }
                await loadMoreContext()
            }
            .task(id: previous) {
                if let previous { await loadNeighbor(previous, direction: .previous) }
            }
            .task(id: next) {
                if let next { await loadNeighbor(next, direction: .next) }
            }
            #if os(macOS)
            .inspector(isPresented: $isInspectorPresented) {
                MacOSStableScrollView {
                    if let currentIllust {
                        VStack(alignment: .leading, spacing: 16) {
                            IllustDetailInfoSection(
                                illust: currentIllust,
                                userSettingStore: userSettingStore,
                                accountStore: accountStore,
                                colorScheme: colorScheme,
                                authorLatestIllusts: currentDetailViewModel.authorLatestIllusts,
                                isLoadingAuthorLatestIllusts: currentDetailViewModel.isLoadingAuthorLatestIllusts,
                                onFetchAuthorLatestIllusts: currentDetailViewModel.fetchAuthorLatestIllustsIfNeeded,
                                isFollowed: $currentDetailViewModel.isFollowed,
                                isBookmarked: $currentDetailViewModel.isBookmarked,
                                totalComments: $currentDetailViewModel.totalComments,
                                isBlockTriggered: $currentDetailViewModel.isBlockTriggered,
                                isCommentsPanelPresented: $isInspectorPresented
                            )

                            Divider()

                            CommentsPanelInlineView(
                                illust: currentIllust,
                                onUserTapped: { userId in
                                    navigationRouter?.push(.user(id: userId))
                                },
                                hasInternalScroll: false
                            )
                        }
                        .padding()
                    }
                }
                .inspectorColumnWidth(min: 300, ideal: 320, max: 480)
            }
            .toolbar {
                macOSToolbar
            }
            .navigationDestination(isPresented: $showPagesWaterfall) {
                if let currentIllust {
                    IllustPagesWaterfallView(
                        illust: currentIllust,
                        currentPage: $currentDetailSubpage
                    )
                }
            }
        #endif
    }

    #if os(macOS)
    @ToolbarContentBuilder
    private var macOSToolbar: some ToolbarContent {
        if currentIllust != nil {
            ToolbarItemGroup(placement: .primaryAction) {
                if currentDetailViewModel.isMultiPage,
                   !currentDetailViewModel.isUgoira,
                   !(currentIllust?.metaPages.isEmpty ?? true) {
                    Button {
                        showPagesWaterfall = true
                    } label: {
                        Image(systemName: "square.grid.2x2")
                    }
                    .help(String(localized: "多页浏览"))
                    .accessibilityLabel(String(localized: "多页浏览"))
                }

                Button {
                    isInspectorPresented.toggle()
                } label: {
                    Image(systemName: "sidebar.right")
                }
                .help("显示或隐藏详细信息")
                .accessibilityLabel("详细信息")

                Menu {
                    if let currentIllust {
                        Button(action: { copyToClipboard(String(currentIllust.id)) }) {
                            Label(String(localized: "复制 ID"), systemImage: "doc.on.doc")
                        }

                        if let shareURL = URL(string: "https://www.pixiv.net/artworks/\(currentIllust.id)") {
                            ShareLink(item: shareURL) {
                                Label(String(localized: "分享"), systemImage: "square.and.arrow.up")
                            }
                        }

                        if currentDetailViewModel.isLoggedIn {
                            Button(action: {
                                if currentDetailViewModel.isBookmarked {
                                    currentDetailViewModel.bookmarkIllust(forceUnbookmark: true)
                                } else {
                                    currentDetailViewModel.bookmarkIllust(
                                        isPrivate: userSettingStore.userSetting.defaultPrivateLike
                                    )
                                }
                            }) {
                                Label(
                                    currentDetailViewModel.isBookmarked
                                        ? String(localized: "取消收藏")
                                        : String(localized: "收藏"),
                                    systemImage: currentDetailViewModel.isBookmarked
                                        ? (currentIllust.bookmarkRestrict == "private" ? "heart.slash.fill" : "heart.fill")
                                        : "heart"
                                )
                            }

                            Divider()

                            Button {
                                Task {
                                    await showSavePanel()
                                }
                            } label: {
                                Label(String(localized: "保存…"), systemImage: "square.and.arrow.down")
                            }

                            if userSettingStore.userSetting.illustDetailSaveSkipLongPress {
                                Button {
                                    Task {
                                        await currentDetailViewModel.saveIllust()
                                    }
                                } label: {
                                    Label(String(localized: "快速保存"), systemImage: "bolt.fill")
                                }
                            }

                            Divider()

                            Button(role: .destructive) {
                                blockCurrentIllust(currentIllust)
                            } label: {
                                Label(String(localized: "屏蔽此作品"), systemImage: "eye.slash")
                            }
                            .sensoryFeedback(.impact(weight: .medium), trigger: currentDetailViewModel.isBlockTriggered)

                            Button(role: .destructive) {
                                blockCurrentUser(currentIllust)
                            } label: {
                                Label(String(localized: "屏蔽此作者"), systemImage: "person.slash")
                            }
                            .sensoryFeedback(.impact(weight: .medium), trigger: currentDetailViewModel.isBlockTriggered)

                            if currentDetailViewModel.isOwnIllust {
                                Divider()

                                Button(role: .destructive) {
                                    currentDetailViewModel.showDeleteConfirmation = true
                                } label: {
                                    Label(String(localized: "删除作品"), systemImage: "trash")
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuIndicator(.hidden)
                .help(String(localized: "更多"))
                .accessibilityLabel(String(localized: "更多"))
            }
        }
    }

    private func copyToClipboard(_ text: String) {
        let pasteBoard = NSPasteboard.general
        pasteBoard.clearContents()
        pasteBoard.setString(text, forType: .string)
        toast.show(String(localized: "已复制"))
    }

    private func blockCurrentIllust(_ illust: Illusts) {
        currentDetailViewModel.isBlockTriggered = true
        try? userSettingStore.addBlockedIllustWithInfo(
            illust.id,
            title: illust.title,
            authorId: illust.user.id.stringValue,
            authorName: illust.user.name,
            thumbnailUrl: illust.imageUrls.squareMedium
        )
        toast.show(String(localized: "已屏蔽作品"))
        dismiss()
    }

    private func blockCurrentUser(_ illust: Illusts) {
        currentDetailViewModel.isBlockTriggered = true
        try? userSettingStore.addBlockedUserWithInfo(
            illust.user.id.stringValue,
            name: illust.user.name,
            account: illust.user.account,
            avatarUrl: illust.user.profileImageUrls?.medium
        )
        toast.show(String(localized: "已屏蔽作者"))
        dismiss()
    }

    private func showSavePanel() async {
        guard currentIllust != nil else { return }

        if currentDetailViewModel.isMultiPageSave() {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.title = "选择保存目录"
            panel.prompt = "保存到此目录"

            let result = await withCheckedContinuation { continuation in
                panel.begin { response in
                    continuation.resume(returning: response)
                }
            }

            guard result == .OK, let url = panel.url else { return }
            await currentDetailViewModel.performSave(to: url)
        } else {
            let panel = NSSavePanel()

            if currentDetailViewModel.isUgoira {
                panel.allowedContentTypes = [.gif]
                panel.nameFieldStringValue = currentDetailViewModel.saveFilename(quality: 0)
                panel.title = "保存动图"
            } else {
                let quality = userSettingStore.userSetting.downloadQuality
                panel.allowedContentTypes = currentDetailViewModel.saveAllowedTypes(quality: quality)
                panel.nameFieldStringValue = currentDetailViewModel.saveFilename(quality: quality)
                panel.title = "保存插画"
            }

            let result = await withCheckedContinuation { continuation in
                panel.begin { response in
                    continuation.resume(returning: response)
                }
            }

            guard result == .OK, let url = panel.url else { return }
            await currentDetailViewModel.performSave(to: url)
        }
    }
    #endif

    @ViewBuilder
    private var loadingIndicator: some View {
        if isLoadingMore || (onDemand != nil && pendingNavigationDirection != nil) {
            ProgressView()
                .padding(10)
                .background(.ultraThinMaterial, in: .capsule)
                .padding(.bottom, 12)
                .transition(.opacity.animation(.easeInOut(duration: 0.25)))
        }
    }

    private func previewImage(for illustID: Int) -> KFCrossPlatformImage? {
        guard let initialPreview, initialPreview.illustID == illustID else { return nil }
        return initialPreview.image
    }

    @ViewBuilder
    private func browserContent(width: CGFloat) -> some View {
        #if os(iOS)
        if let currentIndex {
            let first = horizontalNeighbor == .previous ? max(currentIndex - 1, 0) : currentIndex
            let last = horizontalNeighbor == .next ? min(currentIndex + 1, context.count - 1) : currentIndex
            let items = context
            ZStack(alignment: .topLeading) {
                ForEach((first...last).lazy.map { items[$0] }, id: \.id) { entry in
                    if let illust = entry.artwork ?? resolvedArtworks[entry.id] {
                        let isCurrent = illust.id == currentIllustID
                        IllustDetailView(
                            illust: illust,
                            previewImage: previewImage(for: illust.id),
                            currentPage: isCurrent ? $currentDetailSubpage : .constant(0),
                            containerWidth: width,
                            viewModel: isCurrent ? currentDetailViewModel : nil,
                            showPagesWaterfall: isCurrent ? $showPagesWaterfall : .constant(false)
                        )
                        .frame(width: width)
                        .allowsHitTesting(isCurrent)
                        .accessibilityHidden(!isCurrent)
                        .offset(x: isCurrent ? 0 : (horizontalNeighbor == .previous ? -width : width))
                        .transition(.identity)
                    }
                }
            }
            .modifier(IllustSwipeOffset(offset: $horizontalDragOffset))
        } else {
            unavailableArtwork
        }
        #else
        if let currentIllust {
            IllustDetailView(
                illust: currentIllust,
                previewImage: previewImage(for: currentIllustID),
                currentPage: $currentDetailSubpage,
                containerWidth: nil,
                viewModel: currentDetailViewModel,
                showPagesWaterfall: $showPagesWaterfall
            )
            .id(currentIllustID)
            .frame(maxWidth: .infinity)
        } else {
            unavailableArtwork
        }
        #endif
    }

    private var unavailableArtwork: some View {
        ContentUnavailableView("作品不可用", systemImage: "photo.badge.exclamationmark")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleHorizontalDragChanged(_ translation: CGFloat) {
        if !isHorizontalGestureActive {
            if let destinationID = horizontalTransitionDestinationID,
               let sourceID = horizontalTransitionSourceID,
               let direction = horizontalNeighbor {
                commitHorizontalNavigation(direction, destinationID: destinationID, sourceID: sourceID)
            }
            horizontalTransitionToken += 1
            horizontalTransitionSourceID = currentIllustID
            pendingNavigationDirection = nil
            isHorizontalGestureActive = true
        }
        let direction: IllustDetailNavigationDirection = translation < 0 ? .next : .previous
        let hasTarget = neighborIndex(for: direction).flatMap { artwork(at: $0) } != nil
        let neighbor = hasTarget ? direction : nil
        if horizontalNeighbor != neighbor { horizontalNeighbor = neighbor }
        horizontalDragOffset = hasTarget ? translation : translation * 0.25
    }

    private func handleHorizontalDragEnded(translation: CGFloat, velocity: CGFloat, pageWidth: CGFloat) {
        guard isHorizontalGestureActive else {
            resetHorizontalDrag()
            return
        }

        isHorizontalGestureActive = false
        guard let direction = IllustDetailNavigationDirection.committedSwipe(
            translation: translation, velocity: velocity, pageWidth: pageWidth
        ) else {
            resetHorizontalDrag()
            return
        }
        guard let destinationIndex = neighborIndex(for: direction), let destination = artwork(at: destinationIndex) else {
            resetHorizontalDrag()
            navigate(direction)
            return
        }
        guard let sourceID = horizontalTransitionSourceID else {
            resetHorizontalDrag()
            return
        }

        let destinationID = destination.id
        horizontalNeighbor = direction
        horizontalTransitionDestinationID = destinationID

        let targetOffset = direction == .next ? -pageWidth : pageWidth
        horizontalTransitionToken += 1
        let transitionToken = horizontalTransitionToken
        withAnimation(.easeOut(duration: 0.2), completionCriteria: .logicallyComplete) {
            horizontalDragOffset = targetOffset
        } completion: {
            guard transitionToken == horizontalTransitionToken,
                  self.currentIllustID == sourceID,
                  self.horizontalTransitionDestinationID == destinationID
            else { return }
            self.commitHorizontalNavigation(
                direction,
                destinationID: destinationID,
                sourceID: sourceID
            )
        }
    }

    private func resetHorizontalDrag() {
        horizontalTransitionToken += 1
        let transitionToken = horizontalTransitionToken
        withAnimation(.interactiveSpring(response: 0.35, dampingFraction: 0.86), completionCriteria: .removed) {
            horizontalDragOffset = 0
        } completion: {
            guard transitionToken == horizontalTransitionToken else { return }
            horizontalNeighbor = nil
        }
        isHorizontalGestureActive = false
        horizontalTransitionSourceID = nil
        horizontalTransitionDestinationID = nil
    }

    private func commitHorizontalNavigation(
        _ direction: IllustDetailNavigationDirection,
        destinationID: Int,
        sourceID: Int
    ) {
        guard currentIllustID == sourceID,
              let destinationIndex = neighborIndex(for: direction),
              let destination = artwork(at: destinationIndex), destination.id == destinationID else {
            resetHorizontalDrag()
            return
        }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            selectCurrentIllust(destination, at: destinationIndex)
        }
    }

    private func navigate(_ direction: IllustDetailNavigationDirection) {
        if let index = neighborIndex(for: direction) {
            if let destination = artwork(at: index) {
                move(to: destination, at: index)
            } else {
                pendingNavigationDirection = direction
                let id = context[index].id
                if failedNeighbors.remove(id) != nil { neighborRetries[id, default: 0] &+= 1 }
            }
        } else if direction == .next, canLoadMore {
            pendingNavigationDirection = direction
            requestMoreIfNeeded()
        }
    }

    private func move(to destination: Illusts, at index: Int) {
        withAnimation(.easeInOut(duration: 0.25)) {
            selectCurrentIllust(destination, at: index)
        }
    }

    private func selectCurrentIllust(_ illust: Illusts, at index: Int) {
        horizontalTransitionToken += 1
        horizontalDragOffset = 0
        horizontalNeighbor = nil
        horizontalTransitionSourceID = nil
        horizontalTransitionDestinationID = nil
        currentDetailSubpage = 0
        showPagesWaterfall = false
        pendingNavigationDirection = nil
        currentContextIndex = index
        currentDetailViewModel = IllustDetailViewModel(illust: illust, hasLoadedDetail: onDemand != nil)
        currentIllustID = illust.id
    }

    private func prepareReturnSource(for illustID: Int) {
        transitionSource?.coordinator.prepareReturnSource(for: illustID)
    }

    #if os(iOS)
    private func prefetchAdjacentDetailPreviews() {
        guard let currentIndex else { return }

        ImagePrefetchCoordinator.shared.cancelPending(scope: .detail)

        for index in [currentIndex - 1, currentIndex + 1] where context.indices.contains(index) {
            if let illust = artwork(at: index) { prefetchDetailPreview(for: illust) }
        }
    }

    private func prefetchDetailPreview(for illust: Illusts) {
        if illust.metaPages.isEmpty {
            ImageURLHelper.prefetchImages(from: [illust], quality: 0, maxCount: 1, scope: .detail)
        } else {
            ImageURLHelper.prefetchPageImages(from: illust, quality: 0, pageCount: 1, startingAt: 0, scope: .detail)
        }
    }
    #endif

    private func requestMoreIfNeeded() {
        guard !isLoadingMore, canLoadMore, let currentIndex else { return }
        if onDemand != nil {
            guard pendingNavigationDirection == .next, neighborIndex(for: .next) == nil else { return }
        } else {
            guard loadMore != nil, context.count - 1 - currentIndex <= preloadThreshold else { return }
        }
        isLoadingMore = true
        loadMoreRequestID += 1
    }

    private func loadMoreContext() async {
        defer { isLoadingMore = false }
        if let onDemand {
            synchronizeContext(withIDs: onDemand.artworkIDs())
            guard pendingNavigationDirection == .next, neighborIndex(for: .next) == nil else { return }
            do {
                try await onDemand.loadMore()
                try Task.checkCancellation()
                synchronizeContext(withIDs: onDemand.artworkIDs())
                if pendingNavigationDirection == .next, neighborIndex(for: .next) == nil {
                    pendingNavigationDirection = nil
                }
            } catch {
                if pendingNavigationDirection == .next { pendingNavigationDirection = nil }
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                toast.show(error.localizedDescription)
            }
        } else {
            await loadMore?()
            guard !Task.isCancelled else { return }
            synchronizeContext(with: contextProvider?())
        }
    }

    private func synchronizeContext(with latest: [Illusts]?) {
        if let latest, IllustDetailNavigationItems(artworks: latest) != context {
            updateContext(IllustDetailNavigationContext(latest, selected: currentDetailViewModel.illust))
        }
        consumePendingNavigationIfPossible()
    }

    private func synchronizeContext(withIDs ids: [Int]) {
        if IllustDetailNavigationItems(ids: ids) != context {
            updateContext(IllustDetailNavigationContext(ids: ids, selectedID: currentIllustID))
        }
        consumePendingNavigationIfPossible()
    }

    private func updateContext(_ updated: IllustDetailNavigationContext) {
        if updated.items != context { context = updated.items }
        if currentContextIndex != updated.selectedIndex { currentContextIndex = updated.selectedIndex }
    }

    private func consumePendingNavigationIfPossible() {
        guard let direction = pendingNavigationDirection else { return }
        if let index = neighborIndex(for: direction) {
            if let destination = artwork(at: index) { move(to: destination, at: index) }
        } else if direction == .previous || !canLoadMore {
            pendingNavigationDirection = nil
        }
    }

    private struct NeighborRequest: Equatable {
        let id: Int
        let retry: Int
    }

    private func neighborRequest(for direction: IllustDetailNavigationDirection) -> NeighborRequest? {
        guard onDemand != nil, let index = neighborIndex(for: direction) else { return nil }
        let id = context[index].id
        guard resolvedArtworks[id] == nil else { return nil }
        return NeighborRequest(id: id, retry: neighborRetries[id, default: 0])
    }

    private func loadNeighbor(_ request: NeighborRequest, direction: IllustDetailNavigationDirection) async {
        guard let onDemand, resolvedArtworks[request.id] == nil else { return }
        do {
            let artwork = try await onDemand.fetchArtwork(request.id)
            try Task.checkCancellation()
            resolvedArtworks[request.id] = artwork
            failedNeighbors.remove(request.id)
            #if os(iOS)
            prefetchDetailPreview(for: artwork)
            #endif
            consumePendingNavigationIfPossible()
        } catch {
            guard !Task.isCancelled else { return }
            failedNeighbors.insert(request.id)
            guard pendingNavigationDirection == direction, neighborRequest(for: direction) == request else { return }
            pendingNavigationDirection = nil
            if !(error is CancellationError) { toast.show(error.localizedDescription) }
        }
    }
}
