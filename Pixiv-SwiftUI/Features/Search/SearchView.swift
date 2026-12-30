import SwiftUI
import UniformTypeIdentifiers
import os.log
#if os(iOS)
import PhotosUI
#endif

struct SearchView: View {
    @State private var store = SearchStore.shared
    @State private var vm = SearchViewModel()
    @State private var showClearHistoryConfirmation = false
    @State private var showBlockToast = false
    @Environment(UserSettingStore.self) var userSettingStore
    @State private var navigationRouter = PixivNavigationRouter()

    @State private var pendingIllustId: Int?
    @State private var pendingUserId: String?
    @State private var showProfilePanel = false
    @State private var isHistoryExpanded = false
    @State private var isSearchPresented = false
    @State private var contentWidth: CGFloat = 0
    @State private var pendingResolution: TagQueryResolver.Resolution?
    @State private var pendingResolutionChoices: [Int: String] = [:]
    @State private var pendingResolutionOriginalQuery = ""
    @State private var pendingResolutionIndex = 0
    @State private var editingTag: TagCustomizationTarget?
    @State private var pendingFavoriteTagRemoval: String?
    var accountStore: AccountStore = .shared
    @Environment(\.scenePhase) private var scenePhase

    private func columnCount(for containerWidth: CGFloat) -> Int {
        ResponsiveGrid.columnCount(
            for: containerWidth,
            userSetting: userSettingStore.userSetting
        )
    }

    private func copyToClipboard(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #else
        let pasteBoard = NSPasteboard.general
        pasteBoard.clearContents()
        pasteBoard.setString(text, forType: .string)
        #endif
    }

    private func triggerHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
    }

    private var searchPlacement: SearchFieldPlacement {
        #if os(iOS)
        .navigationBarDrawer(displayMode: .always)
        #else
        .toolbar
        #endif
    }

    var body: some View {
        @Bindable var bindableStore = store
        @Bindable var navigationRouter = navigationRouter

        return NavigationStack(path: $navigationRouter.path) {
            searchHistoryAndTrends
                .navigationTitle("搜索")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
                #endif
                .searchable(
                    text: $bindableStore.searchText,
                    isPresented: $isSearchPresented,
                    placement: searchPlacement,
                    prompt: vm.searchPrompt
                )
                .searchSuggestions {
                    if !store.suggestions.isEmpty || (accountStore.isLoggedIn && store.suggestedID != nil) {
                        searchSuggestions
                    }
                }
                .onSubmit(of: .search, submitSearch)
            .toolbar {
                ToolbarItem {
                    NavigationLink(value: PixivNavigationRoute.favoriteTags) {
                        Label(String(localized: "收藏标签"), systemImage: "tag")
                    }
                    .accessibilityLabel(String(localized: "收藏标签"))
                }
                if accountStore.isLoggedIn {
                    #if os(iOS)
                    if #available(iOS 26.0, *) {
                        ToolbarSpacer(.fixed)
                    }
                    #endif
                    ToolbarItem {
                        Button(action: {
                            vm.startSauceNaoSearch()
                        }) {
                            Image(systemName: "photo.badge.magnifyingglass")
                        }
                        .accessibilityLabel(String(localized: "以图搜图"))
                    }
                }
                #if os(iOS)
                if #available(iOS 26.0, *) {
                    ToolbarSpacer(.fixed)
                }
                ToolbarItem {
                    ProfileButton(accountStore: accountStore, isPresented: $showProfilePanel)
                }
                .hideSharedBackgroundIfAvailable()
                #endif
            }
            .onAppear {
                store.loadSearchHistory()
                store.setSuggestionsActive(isSearchPresented)
            }
            .onDisappear {
                store.setSuggestionsActive(false)
            }
            .onChange(of: isSearchPresented) { _, isPresented in
                store.setSuggestionsActive(isPresented)
            }
            .task {
                await store.fetchTrendTags()
            }
            .task(id: accountStore.isWebLoggedIn) {
                guard accountStore.isWebLoggedIn else { return }
                await store.fetchRecommendedTags()
            }
            .pixivNavigationDestinations(using: navigationRouter)
            .task(id: pendingIllustId) {
                if let illustId = pendingIllustId {
                    isSearchPresented = false
                    defer { pendingIllustId = nil }
                    await vm.loadIllustDetail(illustId: illustId, navigationRouter: navigationRouter)
                }
            }
            .task(id: pendingUserId) {
                if let userId = pendingUserId {
                    isSearchPresented = false
                    defer { pendingUserId = nil }
                    navigationRouter.push(.user(id: userId))
                }
            }
            .overlay {
                if vm.isLoadingDetail {
                    ZStack {
                        Color.black.opacity(0.3)
                        ProgressView()
                            .padding()
                            .background(.regularMaterial)
                            .cornerRadius(12)
                    }
                    .ignoresSafeArea()
                }
            }
            .toast(isPresented: $showBlockToast, message: String(localized: "已屏蔽 Tag"))
            .favoriteTagRemovalConfirmation(pendingTag: $pendingFavoriteTagRemoval)
            .toast(isPresented: $vm.showDetailError, message: vm.errorMessage)
            .toast(isPresented: $vm.showSauceToast, message: vm.sauceToastMessage)
            .sheet(isPresented: $showProfilePanel.preservingSheetPresentation(while: scenePhase)) {
                #if os(iOS)
                ProfilePanelView(
                    accountStore: accountStore,
                    isPresented: $showProfilePanel,
                    parentNavigationRouter: navigationRouter
                )
                #endif
            }
            .sheet(item: $pendingResolution) { resolution in
                AmbiguousSearchTermSheet(
                    term: resolution.ambiguities[pendingResolutionIndex],
                    onSelect: { candidate in
                        pendingResolutionChoices[resolution.ambiguities[pendingResolutionIndex].tokenIndex] = candidate
                        if pendingResolutionIndex + 1 < resolution.ambiguities.count {
                            pendingResolutionIndex += 1
                        } else {
                            let resolved = vm.resolvedQuery(from: resolution, choices: pendingResolutionChoices)
                            let original = pendingResolutionOriginalQuery
                            pendingResolution = nil
                            pendingResolutionChoices = [:]
                            pendingResolutionIndex = 0
                            vm.performResolvedSearch(
                                query: resolved,
                                originalWord: original,
                                navigationRouter: navigationRouter
                            )
                            store.searchText = ""
                            isSearchPresented = false
                        }
                    },
                    onCancel: {
                        pendingResolution = nil
                        pendingResolutionChoices = [:]
                        pendingResolutionIndex = 0
                    }
                )
            }
            .sheet(item: $editingTag) { target in
                NavigationStack {
                    TagCustomizationEditor(
                        tagName: target.tagName,
                        officialTranslation: target.officialTranslation
                    )
                }
            }
            .fileImporter(
                isPresented: $vm.showImageFileImporter,
                allowedContentTypes: [.image],
                allowsMultipleSelection: false,
                onCompletion: vm.handleImportedImage
            )
            #if os(iOS)
            .photosPicker(
                isPresented: $vm.isPhotoPickerPresented,
                selection: $vm.selectedPhotoItem,
                matching: .images
            )
            .onChange(of: vm.selectedPhotoItem) { _, newItem in
                vm.handleSelectedPhotoItem(newItem)
            }
            #endif
            .onChange(of: vm.pendingSauceNaoTarget) { _, target in
                if let target {
                    navigationRouter.push(.sauceNao(requestID: target.requestId))
                    vm.pendingSauceNaoTarget = nil
                }
            }
            .onChange(of: accountStore.navigationRequest, initial: true) { _, newValue in
                if let request = newValue {
                    switch request {
                    case .userDetail(let userId):
                        navigationRouter.push(.user(id: userId))
                    case .illustDetail(let illust):
                        navigationRouter.push(
                            IllustDetailNavigationSessionStore.shared.makeRoute(
                                illust: illust,
                                context: [illust]
                            )
                        )
                    }
                    accountStore.navigationRequest = nil
                }
            }
            .onChange(of: accountStore.accountGeneration) { _, _ in
                navigationRouter.popToRoot()
            }
            .environment(\.pixivNavigationRouter, navigationRouter)
        }
    }

    private var searchSuggestions: some View {
        SearchSuggestionView(
            store: store,
            accountStore: accountStore,
            pendingIllustId: $pendingIllustId,
            pendingUserId: $pendingUserId,
            triggerHaptic: triggerHaptic,
            copyToClipboard: copyToClipboard,
            addBlockedTag: { name, translatedName in
                try? userSettingStore.addBlockedTagWithInfo(name, translatedName: translatedName)
                showBlockToast = true
            }
        )
    }

    private func submitSearch() {
        store.cancelSuggestions()
        guard accountStore.isLoggedIn else { return }
        let submittedText = store.searchText
        guard submittedText.contains(where: { !$0.isWhitespace }) else { return }

        let resolution = vm.resolveDirectSearch(submittedText)
        guard !resolution.normalizedQuery.isEmpty else { return }
        if resolution.ambiguities.isEmpty {
            vm.performResolvedSearch(
                query: resolution.resolvedQuery,
                originalWord: resolution.normalizedQuery,
                navigationRouter: navigationRouter
            )
            store.searchText = ""
            isSearchPresented = false
        } else {
            pendingResolution = resolution
            pendingResolutionOriginalQuery = resolution.normalizedQuery
            pendingResolutionChoices = [:]
            pendingResolutionIndex = 0
        }
    }

    private func trendTagContent(_ tag: TrendTag) -> some View {
        ZStack(alignment: .bottomLeading) {
            CachedAsyncImage(
                urlString: tag.illust.imageUrls.medium,
                aspectRatio: tag.illust.aspectRatio,
                contentMode: .fill
            )
            .clipped()

            LinearGradient(gradient: Gradient(colors: [.clear, .black.opacity(0.7)]), startPoint: .top, endPoint: .bottom)

            VStack(alignment: .leading) {
                Text(tag.tag)
                    .font(.subheadline)
                    .bold()
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if let translated = TagTranslationService.shared.getDisplayTranslation(for: tag.tag, officialTranslation: tag.translatedName), !translated.isEmpty {
                    Text(translated)
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.8))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .cornerRadius(16)
        .contentShape(Rectangle())
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var searchHistoryAndTrends: some View {
        #if os(macOS)
        MacOSStableScrollView { searchHistoryAndTrendsContent }
        #else
        ScrollView { searchHistoryAndTrendsContent }
        #endif
    }

    private var searchHistoryAndTrendsContent: some View {
        let columnCount = columnCount(for: contentWidth)
        return VStack(alignment: .leading) {
                if !store.searchHistory.isEmpty {
                    HStack(spacing: 12) {
                        Text("搜索历史")
                            .font(.headline)

                        Spacer()

                        if accountStore.isLoggedIn {
                            Button(action: {
                                showClearHistoryConfirmation = true
                            }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "trash")
                                    Text("清空")
                                }
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.secondary.opacity(0.12), in: .rect(cornerRadius: 12))
                            }
                            .buttonStyle(.plain)
                            .confirmationDialog(
                                String(localized: "确定要清除所有搜索历史吗？"),
                                isPresented: $showClearHistoryConfirmation,
                                titleVisibility: .visible
                            ) {
                                Button(String(localized: "清除所有"), role: .destructive) {
                                    triggerHaptic()
                                    store.clearHistory()
                                    isHistoryExpanded = false
                                }
                                Button(String(localized: "取消"), role: .cancel) {}
                            }
                        }
                    }
                    .padding(.horizontal)

                    FlowLayout(spacing: 6) {
                        let historyToDisplay = isHistoryExpanded ? store.searchHistory : Array(store.searchHistory.prefix(10))
                        ForEach(historyToDisplay) { tag in
                            Group {
                                if accountStore.isLoggedIn {
                                    Button(action: {
                                        vm.performSearch(word: tag.name, translatedName: tag.translatedName, navigationRouter: navigationRouter)
                                    }) {
                                        TagChip(searchTag: tag)
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    TagChip(searchTag: tag)
                                }
                            }
                            .contextMenu {
                                if vm.isSingleSearchTerm(tag.name) {
                                    FavoriteTagContextMenuItem(
                                        tagName: tag.name,
                                        requestRemoval: { pendingFavoriteTagRemoval = $0 }
                                    )
                                }

                                Button(action: {
                                    copyToClipboard(tag.name)
                                }) {
                                    Label(String(localized: "复制 tag"), systemImage: "doc.on.doc")
                                }

                                if vm.isSingleSearchTerm(tag.name) {
                                    Button {
                                        editingTag = TagCustomizationTarget(
                                            tagName: tag.name,
                                            officialTranslation: tag.translatedName
                                        )
                                    } label: {
                                        Label("编辑译名与别名", systemImage: "pencil")
                                    }
                                }

                                if accountStore.isLoggedIn && vm.isSingleSearchTerm(tag.name) {
                                    Button(action: {
                                        triggerHaptic()
                                        try? userSettingStore.addBlockedTagWithInfo(tag.name, translatedName: tag.translatedName)
                                        showBlockToast = true
                                    }) {
                                        Label(String(localized: "屏蔽 tag"), systemImage: "eye.slash")
                                    }

                                    Button(role: .destructive, action: {
                                        store.removeHistory(tag.name)
                                    }) {
                                        Label(String(localized: "删除"), systemImage: "trash")
                                    }
                                }
                            }
                        }

                        if store.searchHistory.count > 10 {
                            Button(action: {
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                    isHistoryExpanded.toggle()
                                }
                            }) {
                                HStack(spacing: 4) {
                                    Text(isHistoryExpanded ? String(localized: "收起") : String(localized: "更多"))
                                    Image(systemName: isHistoryExpanded ? "chevron.up" : "chevron.down")
                                }
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.secondary.opacity(0.12))
                                .cornerRadius(12)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }

                if accountStore.isWebLoggedIn {
                    Group {
                        if store.isLoadingRecommendedTags {
                            SkeletonRecommendedSearchTagsList()
                                .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                        } else if !store.recommendedSearchTags.isEmpty {
                            VStack(alignment: .leading) {
                                Text("推荐标签")
                                    .font(.headline)
                                    .padding(.horizontal)
                                    .padding(.top)

                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 12) {
                                        ForEach(store.recommendedSearchTags) { tag in
                                            Button(action: {
                                                vm.performSearch(word: tag.tag, translatedName: tag.translatedName, navigationRouter: navigationRouter)
                                            }) {
                                                trendTagContent(tag)
                                                    .frame(width: 140, height: 140)
                                                    .contentShape(Rectangle())
                                                    .clipShape(RoundedRectangle(cornerRadius: 16))
                                            }
                                            .buttonStyle(.plain)
                                            .contextMenu {
                                                Button {
                                                    editingTag = TagCustomizationTarget(
                                                        tagName: tag.tag,
                                                        officialTranslation: tag.translatedName
                                                    )
                                                } label: {
                                                    Label("编辑译名与别名", systemImage: "pencil")
                                                }
                                            }
                                        }
                                    }
                                    .padding(.horizontal)
                                }
                            }
                            .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                        }
                    }
                }

                SpotlightPreview()

                IllustRankingPreview()

                Text("热门标签")
                    .font(.headline)
                    .padding(.horizontal)
                    .padding(.top)

                Group {
                    if store.isLoadingTrendTags && store.trendTags.isEmpty {
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(0..<columnCount, id: \.self) { _ in
                                LazyVStack(spacing: 10) {
                                    ForEach(0..<3, id: \.self) { _ in
                                        SkeletonTrendTag()
                                    }
                                }
                                .frame(maxWidth: .infinity)
                            }
                        }
                        .padding(.horizontal)
                        .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                    } else if !accountStore.isLoggedIn && store.trendTags.isEmpty {
                        HStack {
                            Spacer()
                            VStack(spacing: 8) {
                                Image(systemName: "person.crop.circle.badge.questionmark")
                                    .font(.system(size: 32))
                                    .foregroundColor(.secondary)
                                Text("登录后查看热门标签")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        .frame(height: 120)
                    } else if !store.trendTags.isEmpty {
                        let trendTagColumns = vm.trendTagColumns(columnCount: columnCount, spacing: 10)
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(trendTagColumns.indices, id: \.self) { columnIndex in
                                LazyVStack(spacing: 10) {
                                    ForEach(trendTagColumns[columnIndex]) { tag in
                                        Group {
                                            if accountStore.isLoggedIn {
                                                Button(action: {
                                                    vm.performSearch(word: tag.tag, translatedName: tag.translatedName, navigationRouter: navigationRouter)
                                                }) {
                                                    trendTagContent(tag)
                                                }
                                                .buttonStyle(.plain)
                                            } else {
                                                trendTagContent(tag)
                                            }
                                        }
                                        .contextMenu {
                                            FavoriteTagContextMenuItem(
                                                tagName: tag.tag,
                                                requestRemoval: { pendingFavoriteTagRemoval = $0 }
                                            )

                                            Button(action: {
                                                copyToClipboard(tag.tag)
                                            }) {
                                                Label(String(localized: "复制 tag"), systemImage: "doc.on.doc")
                                            }

                                            Button {
                                                editingTag = TagCustomizationTarget(
                                                    tagName: tag.tag,
                                                    officialTranslation: tag.translatedName
                                                )
                                            } label: {
                                                Label("编辑译名与别名", systemImage: "pencil")
                                            }

                                            if accountStore.isLoggedIn {
                                                Button(action: {
                                                    triggerHaptic()
                                                    try? userSettingStore.addBlockedTagWithInfo(tag.tag, translatedName: tag.translatedName)
                                                    showBlockToast = true
                                                }) {
                                                    Label(String(localized: "屏蔽 tag"), systemImage: "eye.slash")
                                                }
                                            }
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity)
                            }
                        }
                        .padding(.horizontal)
                        .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                    }
                }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if width > 0 { contentWidth = width }
        }
    }
}

#Preview {
    SearchView()
}

private struct AmbiguousSearchTermSheet: View {
    let term: TagQueryResolver.AmbiguousTerm
    let onSelect: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            List(term.candidates, id: \.self) { candidate in
                Button(candidate) {
                    onSelect(candidate)
                }
                .foregroundStyle(.primary)
            }
            .navigationTitle("选择标签")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
            }
        }
    }
}

#Preview {
    AmbiguousSearchTermSheet(
        term: TagQueryResolver.AmbiguousTerm(
            tokenIndex: 0,
            text: "示例",
            candidates: ["标签一", "标签二"]
        ),
        onSelect: { _ in },
        onCancel: {}
    )
}
