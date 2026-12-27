import SwiftUI
import Kingfisher

struct NovelReaderView: View {
    let novelId: Int
    @State private var store: NovelReaderStore
    @Environment(UserSettingStore.self) private var userSettingStore
    @Environment(ToastPresenter.self) private var toast
    @Environment(\.pixivNavigationRouter) private var navigationRouter
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false
    @State private var showSeriesNavigation = false
    @State private var selectedTab = 0
    @State private var scrollProxy: ScrollViewProxy?
    @State private var scrollPositionID: Int?
    @State private var stableParagraphID: Int?
    @State private var fontSizeAnchor: Int?
    @State private var isEditingFontSize = false
    @State private var isRestoringTypography = false
    @State private var typographyTask: Task<Void, Never>?
    @State private var isReaderVisible = false
    @State private var fontNotice = NovelReaderFontNotice()

    private struct Typography: Equatable {
        let size: CGFloat
        let family: ReaderFontFamily
        let customFontName: String?
        let isCustomFontAvailable: Bool
        let isBuiltinFontAvailable: Bool
    }

    private var typography: Typography {
        let settings = store.settings
        return Typography(
            size: settings.fontSize,
            family: settings.fontFamily,
            customFontName: settings.customFontPostScriptName,
            isCustomFontAvailable: settings.customFontPostScriptName.map { NovelFontStore.shared.contains($0) } ?? false,
            isBuiltinFontAvailable: NovelFontStore.shared.isAvailable(settings.fontFamily)
        )
    }

    private var missingFontName: String? {
        let fontStore = NovelFontStore.shared
        guard fontStore.isLoaded else { return nil }
        if let name = store.settings.customFontPostScriptName {
            return fontStore.contains(name) ? nil : name
        }
        let family = store.settings.fontFamily
        return fontStore.isAvailable(family) ? nil : family.postScriptName
    }

    init(novelId: Int) {
        self.novelId = novelId
        let initialStore = NovelReaderStore(novelId: novelId)
        _store = State(initialValue: initialStore)
        _scrollPositionID = State(initialValue: initialStore.savedIndex)
        _stableParagraphID = State(initialValue: initialStore.savedIndex)
    }

    var body: some View {
        @Bindable var store = store
        ZStack {
            readerBackground
            contentView
        }
        .navigationTitle(store.displayTitle ?? store.novel?.title ?? "加载中...")
        #if !os(macOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if os(iOS)
        .toolbar(.hidden, for: .tabBar)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button(action: {
                        Task {
                            await store.toggleBookmark()
                        }
                    }) {
                        Label(
                            store.isBookmarked ? "取消收藏" : "点赞收藏",
                            systemImage: store.isBookmarked ? "heart.fill" : "heart"
                        )
                    }

                    Divider()

                    #if os(macOS)
                    Button(action: {
                        // 延迟一帧开启，避免与 Menu 动画冲突导致 task_name_port 警告
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            showSettings = true
                        }
                    }) {
                        Label("阅读设置", systemImage: "textformat.size")
                    }
                    #else
                    Button(action: { showSettings = true }) {
                        Label("阅读设置", systemImage: "textformat.size")
                    }
                    #endif

                    if store.hasSeriesNavigation {
                        Divider()

                        Button(action: { showSeriesNavigation = true }) {
                            Label("系列导航", systemImage: "list.bullet")
                        }
                    }

                    Button(action: {
                        Task { @MainActor in
                            if store.settings.translationDisplayMode == .translationOnly {
                                await store.toggleTranslationForTranslationOnly()
                            } else {
                                await store.toggleTranslation()
                            }
                        }
                    }) {
                        Label(
                            store.isTranslationEnabled ? "显示原文" : "全文翻译",
                            systemImage: "globe"
                        )
                    }

                    Divider()

                    ShareLink(item: "https://www.pixiv.net/novel/show.php?id=\(novelId)") {
                        Label("分享链接", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuIndicator(.hidden)
            }
        }
        #if os(macOS)
        .popover(isPresented: $showSettings) {
            NovelReaderSettingsView(store: store, onFontSizeEditingChanged: fontSizeEditingChanged)
                .frame(width: 320, height: 420)
                .popoverCompactify()
        }
        #else
        .sheet(isPresented: $showSettings) {
            NovelReaderSettingsView(store: store, onFontSizeEditingChanged: fontSizeEditingChanged)
        }
        #endif
        .sheet(isPresented: $showSeriesNavigation) {
            if let navigation = store.seriesNavigation {
                SeriesNavigationView(navigation: navigation) { selectedNovelId in
                    showSeriesNavigation = false
                    DispatchQueue.main.async {
                        openSeriesNovel(selectedNovelId)
                    }
                }
            }
        }
        .task {
            await NovelFontStore.shared.load()
            NovelFontStore.shared.refreshSystemFonts()
            await store.fetch()
        }
        .task(id: store.scriptConversionRequest) {
            await store.refreshScriptPresentation()
        }
        .onAppear {
            isReaderVisible = true
            fontNotice = NovelReaderFontNotice()
            notifyMissingFont()
        }
        .onChange(of: missingFontName) { _, _ in
            notifyMissingFont()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { NovelFontStore.shared.refreshSystemFonts() }
        }
        .onChange(of: showSettings) { _, showing in
            if !showing && isEditingFontSize {
                fontSizeEditingChanged(false)
            }
        }
        .onChange(of: typography) { _, _ in
            if !isEditingFontSize {
                restoreTypographyPosition(anchor: stableParagraphID ?? scrollPositionID)
            }
        }
        .onChange(of: store.scriptPresentationRevision) { _, _ in
            if !isEditingFontSize {
                restoreTypographyPosition(anchor: stableParagraphID ?? scrollPositionID)
            }
        }
        .onDisappear {
            isReaderVisible = false
            typographyTask?.cancel()
            typographyTask = nil
            isRestoringTypography = false
            if let firstVisible = stableParagraphID ?? scrollPositionID {
                store.savePositionOnDisappear(firstVisible: firstVisible)
            }
        }
    }

    private func notifyMissingFont() {
        guard isReaderVisible else { return }
        if let message = fontNotice.message(for: store.settings) {
            toast.show(message, duration: 4)
        }
    }

    private func fontSizeEditingChanged(_ editing: Bool) {
        if editing {
            typographyTask?.cancel()
            typographyTask = nil
            isRestoringTypography = false
            fontSizeAnchor = stableParagraphID ?? scrollPositionID
        }
        isEditingFontSize = editing
        if !editing {
            restoreTypographyPosition(anchor: fontSizeAnchor)
            fontSizeAnchor = nil
        }
    }

    private func restoreTypographyPosition(anchor: Int?) {
        typographyTask?.cancel()
        guard let anchor, let proxy = scrollProxy, !store.isLoading else {
            isRestoringTypography = false
            typographyTask = nil
            return
        }
        isRestoringTypography = true
        typographyTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            proxy.scrollTo(anchor, anchor: .top)
            scrollPositionID = anchor
            stableParagraphID = anchor
            await Task.yield()
            guard !Task.isCancelled else { return }
            isRestoringTypography = false
            typographyTask = nil
        }
    }

    @ViewBuilder
    private var readerBackground: some View {
        Color(store.settings.theme.backgroundColor)
            .ignoresSafeArea()
    }

    @ViewBuilder
    private var contentView: some View {
        if store.isLoading {
            novelReaderSkeleton
                .transition(.opacity.animation(.easeInOut(duration: 0.25)))
        } else if let error = store.error {
            ErrorStateView(message: error.localizedDescription, retryAction: {
                Task {
                    await store.fetch()
                }
            })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Spacer().frame(height: 20)

                        if let translationError = store.translationError {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle")
                                    .foregroundColor(.orange)
                                Text(translationError)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.orange.opacity(0.1))
                            .cornerRadius(8)
                            .padding(.bottom, 12)
                        }

                        contentSection

                        if store.hasSeriesNavigation {
                            Divider()
                                .padding(.vertical, 20)

                            seriesNavigationSection
                        }

                        Spacer(minLength: 100)
                    }
                    .padding(.horizontal, store.settings.horizontalPadding)
                    .scrollTargetLayout()
                }
                .scrollPositionCompat(id: $scrollPositionID)
                .onChange(of: scrollPositionID) { _, newValue in
                    guard !isEditingFontSize, !isRestoringTypography else { return }
                    if let index = newValue {
                        stableParagraphID = index
                        store.saveProgress(index: index)
                    }
                }
                .onAppear {
                    scrollProxy = proxy
                    performRestorePosition()
                }
                .onChange(of: store.isLoading) { _, loading in
                    if !loading {
                        performRestorePosition()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .novelReaderShouldRestorePosition)) { _ in
                    performRestorePosition()
                }
                .overlay(alignment: .bottomLeading) {
                    if !store.spans.isEmpty {
                        ReadingProgressTag(percentage: progressPercentage)
                            .padding(.leading, store.settings.horizontalPadding)
                            .padding(.bottom, 20)
                    }
                }
            }
            .transition(.opacity.animation(.easeInOut(duration: 0.25)))
        }
    }

    private var novelReaderSkeleton: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 标题骨架
                SkeletonView(height: 22, width: 280, cornerRadius: 4)
                    .padding(.top, 20)

                // 模拟段落 - 每组 3-4 行文本
                Group {
                    SkeletonView(height: 14, width: nil, cornerRadius: 2)
                    SkeletonView(height: 14, width: nil, cornerRadius: 2)
                    SkeletonView(height: 14, width: 200, cornerRadius: 2)
                }

                Group {
                    SkeletonView(height: 14, width: nil, cornerRadius: 2)
                    SkeletonView(height: 14, width: nil, cornerRadius: 2)
                    SkeletonView(height: 14, width: nil, cornerRadius: 2)
                    SkeletonView(height: 14, width: 160, cornerRadius: 2)
                }

                // 模拟插图
                SkeletonRoundedRectangle(height: 200)

                Group {
                    SkeletonView(height: 14, width: nil, cornerRadius: 2)
                    SkeletonView(height: 14, width: nil, cornerRadius: 2)
                    SkeletonView(height: 14, width: nil, cornerRadius: 2)
                    SkeletonView(height: 14, width: 180, cornerRadius: 2)
                }

                Group {
                    SkeletonView(height: 14, width: nil, cornerRadius: 2)
                    SkeletonView(height: 14, width: 220, cornerRadius: 2)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var progressPercentage: Int {
        guard !store.spans.isEmpty else { return 0 }
        let currentIndex = scrollPositionID ?? 0
        return Int(Double(currentIndex) / Double(store.spans.count) * 100)
    }

    private func performRestorePosition() {
        guard !store.hasRestoredPosition else { return }

        // 如果没有保存的进度，直接设置标志并返回（首次打开新小说的情况）
        guard let index = store.savedIndex else {
            store.hasRestoredPosition = true
            return
        }

        guard let proxy = scrollProxy else { return }

        guard !store.isLoading else { return }

        guard !store.spans.isEmpty else { return }

        // 标记为已恢复，之后的操作才能进行保存
        store.hasRestoredPosition = true

        let safeIndex = min(max(index, 0), store.spans.count - 1)

        // 瞬间跳转到目标位置，不使用动画
        proxy.scrollTo(safeIndex, anchor: .top)

        // 同步当前的追踪 ID
        scrollPositionID = safeIndex
        stableParagraphID = safeIndex
    }

    private var contentSection: some View {
        ForEach(store.spans) { span in
            if let displayText = store.displayTexts[span.id] {
                NovelSpanRenderer(
                    span: span,
                    displayText: displayText,
                    store: store,
                    paragraphIndex: span.id,
                    onImageTap: { illustId in
                        navigationRouter?.push(.illustLoader(id: illustId))
                    },
                    onLinkTap: { url in
                        openExternalLink(url)
                    }
                )
                .id(span.id)
                .onAppear {
                    store.paragraphAppeared(index: span.id)
                }
                .onDisappear {
                    store.paragraphDisappeared(index: span.id)
                }
            }
        }
    }

    @ViewBuilder
    private var seriesNavigationSection: some View {
        if let navigation = store.seriesNavigation, navigation.hasAdjacentNovel {
            VStack(spacing: 12) {
                if let prev = navigation.prevNovel {
                    Button(action: {
                        openSeriesNovel(prev.id)
                    }) {
                        HStack {
                            Image(systemName: "chevron.left")
                            VStack(alignment: .leading) {
                                Text("上一章")
                                    .font(.caption)
                                Text(prev.title)
                                    .font(.subheadline)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding()
                        .background(Color.gray.opacity(0.1))
                        .cornerRadius(8)
                    }
                    .buttonStyle(.plain)
                }

                if let next = navigation.nextNovel {
                    Button(action: {
                        openSeriesNovel(next.id)
                    }) {
                        HStack {
                            Spacer()
                            Text(next.title)
                                .font(.subheadline)
                                .lineLimit(1)
                            VStack(alignment: .trailing) {
                                Text("下一章")
                                    .font(.caption)
                                Image(systemName: "chevron.right")
                            }
                        }
                        .padding()
                        .background(Color.gray.opacity(0.1))
                        .cornerRadius(8)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 20)
        }
    }

    private func openSeriesNovel(_ novelId: Int) {
        navigationRouter?.push(.novelReader(id: novelId))
    }

    private func openExternalLink(_ url: String) {
        guard let url = URL(string: url) else { return }
        #if canImport(UIKit)
        UIApplication.shared.open(url)
        #endif
    }
}

struct SeriesNavigationView: View {
    let navigation: SeriesNavigation
    let onSelectNovel: (Int) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let prev = navigation.prevNovel {
                    Section("上一章") {
                        Button(action: {
                            selectNovel(prev.id)
                        }) {
                            HStack {
                                Image(systemName: "chevron.left")
                                Text(prev.title)
                                Spacer()
                            }
                        }
                    }
                }

                if let next = navigation.nextNovel {
                    Section("下一章") {
                        Button(action: {
                            selectNovel(next.id)
                        }) {
                            HStack {
                                Text(next.title)
                                Spacer()
                                Image(systemName: "chevron.right")
                            }
                        }
                    }
                }
            }
            .navigationTitle("系列导航")
            #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func selectNovel(_ novelId: Int) {
        dismiss()
        DispatchQueue.main.async {
            onSelectNovel(novelId)
        }
    }
}

#Preview {
    NovelReaderView(novelId: 12345)
        .environment(UserSettingStore.shared)
        .withGlobalToast()
}
