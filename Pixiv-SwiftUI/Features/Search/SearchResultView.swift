import SwiftUI
import os.log

struct SearchResultView: View {
    let word: String
    let originalWord: String?
    let preloadToken: UUID?
    @State private var store: SearchResultStore
    @State private var vm: SearchResultViewModel
    @State private var selectedTab = 0
    @State private var searchTask: Task<Void, Never>?
    @State private var favoriteTagsStore = FavoriteTagsStore.shared
    @State private var pendingFavoriteTagRemoval: String?
    @Environment(UserSettingStore.self) var settingStore
    @Environment(AccountStore.self) var accountStore
    @Environment(ThemeManager.self) var themeManager
    @Environment(ToastPresenter.self) private var toast
    @Environment(\.dismiss) private var dismiss
    let instanceId = UUID()

    private var viewId: String {
        "\(instanceId)"
    }

    private var skeletonItemCount: Int {
        #if os(macOS)
        32
        #else
        12
        #endif
    }

    private var favoriteTagName: String? {
        let candidate = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty,
              !candidate.contains(where: \.isWhitespace),
              !candidate.hasPrefix("-"),
              candidate.caseInsensitiveCompare("OR") != .orderedSame
        else {
            return nil
        }
        if let originalWord {
            let original = originalWord.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !original.isEmpty,
                  !original.contains(where: \.isWhitespace),
                  !original.hasPrefix("-"),
                  original.caseInsensitiveCompare("OR") != .orderedSame
            else {
                return nil
            }
        }
        return candidate
    }

    private func toggleFavoriteTag(_ tagName: String) {
        if favoriteTagsStore.isFavorite(tagName) {
            pendingFavoriteTagRemoval = tagName
            return
        }

        do {
            try favoriteTagsStore.add(tagName: tagName)
            toast.show(String(localized: "已收藏标签"))
        } catch {
            toast.show(error.localizedDescription)
        }
    }

    private func scheduleSearch(_ operation: @escaping @MainActor () async -> Void) {
        searchTask?.cancel()
        vm.cancelRequests()
        searchTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    init(word: String, preloadToken: UUID?, originalWord: String? = nil) {
        self.word = word
        self.originalWord = originalWord
        self.preloadToken = preloadToken
        let storeInstance = SearchResultStore()
        _store = State(initialValue: storeInstance)
        _vm = State(initialValue: SearchResultViewModel(
            word: word,
            originalWord: originalWord,
            preloadToken: preloadToken,
            store: storeInstance,
            settingStore: UserSettingStore.shared,
            accountStore: AccountStore.shared
        ))
    }

    @ViewBuilder
    private func resultContent(metrics: GridMetrics, userColumnCount: Int) -> some View {
        if selectedTab == 0 && vm.illustPager.isLoading && store.illustResults.isEmpty {
            SkeletonIllustWaterfallGrid(columnCount: metrics.columnCount, itemCount: skeletonItemCount, width: metrics.contentWidth)
                .padding(.horizontal, metrics.horizontalInset)
        } else if selectedTab == 0 {
            illustTabContent(metrics: metrics)
        } else if selectedTab == 1 {
            novelTabContent
        } else {
            userTabContent(columnCount: userColumnCount)
        }
    }

    private func illustTabContent(metrics: GridMetrics) -> some View {
        VStack(spacing: 12) {
            if vm.filteredIllusts.isEmpty && !store.illustResults.isEmpty && settingStore.blockedTags.contains(word) {
                VStack(spacing: 20) {
                    Image(systemName: "eye.slash").font(.system(size: 60)).foregroundStyle(.secondary)
                    Text("标签 \"\(word)\" 已被屏蔽").font(.title2)
                    Text("您已屏蔽此标签，因此没有显示相关插画").foregroundStyle(.secondary)
                    Button("取消屏蔽") { try? settingStore.removeBlockedTag(word) }
                        .adaptiveGlassButtonStyle(color: themeManager.currentColor)
                }
                .padding()
                .frame(minHeight: 300)
            } else if vm.filteredIllusts.isEmpty && vm.illustPager.hasLoaded && vm.illustPager.next == nil && vm.illustPager.error == nil {
                ContentUnavailableView("没有找到插画", systemImage: "magnifyingglass", description: Text("尝试搜索其他标签"))
                    .frame(minHeight: 300)
            }
            IllustFeedGrid(
                items: vm.filteredIllusts,
                metrics: metrics,
                contextProvider: { vm.filteredIllusts },
                hasMore: { vm.illustPager.next != nil },
                loadMore: { await vm.loadMoreIllustResults() },
                shouldBlur: { vm.shouldBlurFromCache(for: $0) },
                showsBookmarkCount: vm.shouldShowIllustBookmarkCount
            )
            FeedFooter(pager: vm.illustPager, count: vm.filteredIllusts.count,
                       pausedDescription: "继续加载会再向后查找可显示的插画") { manual in
                if vm.illustPager.failedRefresh {
                    await vm.performIllustSearch()
                } else {
                    await vm.loadMoreIllustResults(manual: manual)
                }
            }
        }
    }

    private var novelTabContent: some View {
        VStack(spacing: 12) {
            if vm.filteredNovels.isEmpty && vm.novelPager.hasLoaded && vm.novelPager.next == nil && vm.novelPager.error == nil {
                ContentUnavailableView("没有找到小说", systemImage: "book.closed", description: Text("尝试搜索其他标签"))
                    .frame(minHeight: 300)
            }
            LazyVStack(spacing: 12) {
                ForEach(vm.filteredNovels) { novel in
                    NovelDetailNavigationLink(novel: novel) {
                        NovelListCard(novel: novel, showsBookmarkCount: vm.shouldShowNovelBookmarkCount)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            FeedFooter(pager: vm.novelPager, count: vm.filteredNovels.count,
                       pausedDescription: "继续加载会再向后查找可显示的小说") { manual in
                if vm.novelPager.failedRefresh {
                    await vm.performNovelSearch(force: true)
                } else {
                    await vm.loadMoreNovelResults(manual: manual)
                }
            }
        }
    }

    private func userTabContent(columnCount: Int) -> some View {
        VStack(spacing: 12) {
            if vm.filteredUsers.isEmpty && !store.userResults.isEmpty && !store.isLoading && !store.userPager.isLoading && store.userPager.error == nil {
                ContentUnavailableView("没有找到画师", systemImage: "eye.slash", description: Text("您已屏蔽所有搜索到的画师"))
                    .frame(minHeight: 300)
            } else if vm.filteredUsers.isEmpty && !store.isLoading && store.userPager.next == nil && !store.userPager.isLoading && store.userPager.error == nil {
                ContentUnavailableView("没有找到画师", systemImage: "person", description: Text("尝试搜索其他标签"))
                    .frame(minHeight: 300)
            }
            UserFeedGrid(users: vm.filteredUsers, columnCount: columnCount)
            FeedFooter(pager: store.userPager, count: vm.filteredUsers.count) { manual in
                if store.userPager.failedRefresh {
                    await store.refreshUsers(word: vm.usersQuery)
                } else {
                    await store.loadMoreUsers(word: vm.usersQuery, manual: manual)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var searchToolbar: some ToolbarContent {
        if selectedTab == 0,
           vm.filterState.searchTarget != .titleAndCaption,
           let favoriteTagName {
            ToolbarItem {
                Button {
                    toggleFavoriteTag(favoriteTagName)
                } label: {
                    Label(
                        favoriteTagsStore.isFavorite(favoriteTagName)
                            ? String(localized: "取消收藏标签")
                            : String(localized: "收藏标签"),
                        systemImage: favoriteTagsStore.isFavorite(favoriteTagName) ? "tag.slash" : "tag"
                    )
                }
                .accessibilityLabel(
                    favoriteTagsStore.isFavorite(favoriteTagName)
                        ? String(localized: "取消收藏标签")
                        : String(localized: "收藏标签")
                )
            }
        }

        if selectedTab == 0 {
            ToolbarItemGroup(placement: .primaryAction) {
                SearchFiltersButton(filterState: $vm.filterState)
                SearchSortButton(
                    sortOption: $vm.sortOption,
                    isPremium: accountStore.currentAccount?.isPremium == 1,
                    contentType: .illust
                )
            }
        } else if selectedTab == 1 {
            ToolbarItemGroup(placement: .primaryAction) {
                SearchFiltersButton(filterState: $vm.filterState)
                SearchSortButton(
                    sortOption: $vm.novelSortOption,
                    isPremium: accountStore.currentAccount?.isPremium == 1,
                    contentType: .novel
                )
            }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let metrics = GridMetrics(containerWidth: proxy.size.width, userSetting: settingStore.userSetting)
            let userColumnCount = GridMetrics.users(containerWidth: proxy.size.width).columnCount

            ScrollView {
                VStack(spacing: 0) {
                    Picker("类型", selection: $selectedTab) {
                        Text("插画").tag(0)
                        Text("小说").tag(1)
                        Text("画师").tag(2)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .padding(.bottom, 8)

                    resultContent(metrics: metrics, userColumnCount: userColumnCount)
                }
            }
            .feedRefreshable {
                searchTask?.cancel()
                vm.cancelRequests()
                await vm.performCurrentTabSearch(selectedTab: selectedTab, force: true)
            }
            .illustDetailNavigationSourceScope()
            .navigationTitle(word)
            .toolbar { searchToolbar }
            .onChange(of: accountStore.accountGeneration) { _, _ in
                vm.resetResults(accountChanged: true)
                scheduleSearch { await vm.performCurrentTabSearch(selectedTab: selectedTab) }
            }
            .onChange(of: vm.sortOption) { _, _ in
                guard selectedTab == 0 else { return }
                scheduleSearch {
                    await vm.performIllustSearch()
                }
            }
            .onChange(of: vm.novelSortOption) { _, _ in
                guard selectedTab == 1 else { return }
                scheduleSearch {
                    await vm.performNovelSearch()
                }
            }
            .onChange(of: vm.filterState) { _, _ in
                vm.resetResults(accountChanged: false)
                scheduleSearch { await vm.performCurrentTabSearch(selectedTab: selectedTab) }
            }
            .onChange(of: store.illustResults) { _, _ in vm.recalculateFilteredResults() }
            .onChange(of: store.novelResults) { _, _ in vm.recalculateFilteredResults() }
            .onChange(of: store.userResultsRevision) { _, _ in vm.recalculateFilteredResults() }
            .onAppear { vm.recalculateFilteredResults() }
            .onChange(of: selectedTab) { _, newValue in
                AppLog.search.debug("selectedTab changed to \(newValue)")
                scheduleSearch { await vm.performCurrentTabSearch(selectedTab: newValue) }
            }
            .onAppear {
                AppLog.search.debug("Appeared: word='\(word)', viewId=\(viewId)")
            }
            .task {
                AppLog.search.debug("task started: word='\(word)', viewId=\(viewId)")
                vm.cancelRequests()
                await vm.performCurrentTabSearch(selectedTab: selectedTab)
            }
            .onDisappear {
                searchTask?.cancel()
                searchTask = nil
                vm.cancelRequests()
                AppLog.search.debug("disappeared: word='\(word)', viewId=\(viewId)")
            }
            .onFilterSettingsChange(from: settingStore, perform: vm.recalculateFilteredResults)
        }
        .favoriteTagRemovalConfirmation(pendingTag: $pendingFavoriteTagRemoval)
    }
}

#Preview {
    NavigationStack {
        SearchResultView(word: "测试", preloadToken: nil)
    }
}

private struct SearchFiltersButton: View {
    @Binding var filterState: SearchFilterState
    @State private var isPresentingSheet = false

    var body: some View {
        Button {
            isPresentingSheet = true
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .symbolVariant(filterState.hasActiveFilters ? .fill : .none)
        }
        #if os(macOS)
        .popover(isPresented: $isPresentingSheet, arrowEdge: .bottom) {
            SearchFiltersSheet(filterState: $filterState)
                .frame(width: 360)
        }
        #else
        .sheet(isPresented: $isPresentingSheet) {
            SearchFiltersSheet(filterState: $filterState)
        }
        #endif
    }
}

private struct SearchFiltersSheet: View {
    @Binding var filterState: SearchFilterState
    @Environment(\.dismiss) private var dismiss

    @State private var draftState: SearchFilterState
    @State private var isDateRangeEnabled: Bool

    private let minDate: Date

    init(filterState: Binding<SearchFilterState>) {
        _filterState = filterState
        let initialState = filterState.wrappedValue
        _draftState = State(initialValue: initialState)
        _isDateRangeEnabled = State(initialValue: initialState.hasDateRange)
        minDate = Calendar.current.date(from: DateComponents(year: 2007, month: 8, day: 1)) ?? .distantPast
    }

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 16) {
            Text("筛选")
                .font(.headline)

            bookmarkFilterSection
            searchTargetSection
            aiFilterSection
            dateRangeSection

            HStack {
                Button("重置") {
                    resetFilters()
                }

                Spacer()

                Button("取消") {
                    dismiss()
                }

                Button("应用") {
                    applyFilters()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        #else
        NavigationStack {
            Form {
                bookmarkFilterSection
                searchTargetSection
                aiFilterSection
                dateRangeSection
            }
            .navigationTitle("筛选")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        applyFilters()
                    }
                }

                ToolbarItem(placement: .bottomBar) {
                    Button("重置") {
                        resetFilters()
                    }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
        #endif
    }

    private var bookmarkFilterSection: some View {
        Section("收藏阈值") {
            Picker("收藏阈值", selection: $draftState.bookmarkFilter) {
                ForEach(BookmarkFilterOption.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }
        }
    }

    private var searchTargetSection: some View {
        Section("搜索范围") {
            Picker("搜索范围", selection: $draftState.searchTarget) {
                ForEach(SearchTargetOption.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }
        }
    }

    private var aiFilterSection: some View {
        Section("内容过滤") {
            Toggle("显示 AI 生成作品", isOn: $draftState.showsAIGeneratedWorks)
        }
    }

    private var dateRangeSection: some View {
        Section("时间范围") {
            Toggle("启用时间筛选", isOn: $isDateRangeEnabled)

            if isDateRangeEnabled {
                DatePicker(
                    "开始日期",
                    selection: Binding(
                        get: { draftState.startDate ?? draftState.endDate ?? Date() },
                        set: { draftState.startDate = $0 }
                    ),
                    in: minDate...Date(),
                    displayedComponents: .date
                )

                DatePicker(
                    "结束日期",
                    selection: Binding(
                        get: { draftState.endDate ?? draftState.startDate ?? Date() },
                        set: { draftState.endDate = $0 }
                    ),
                    in: minDate...Date(),
                    displayedComponents: .date
                )
            }
        }
    }

    private func resetFilters() {
        draftState = SearchFilterState()
        isDateRangeEnabled = false
    }

    private func applyFilters() {
        if isDateRangeEnabled {
            var normalizedStartDate = Calendar.current.startOfDay(for: draftState.startDate ?? Date())
            var normalizedEndDate = Calendar.current.startOfDay(for: draftState.endDate ?? normalizedStartDate)

            if normalizedStartDate > normalizedEndDate {
                swap(&normalizedStartDate, &normalizedEndDate)
            }

            draftState.startDate = normalizedStartDate
            draftState.endDate = normalizedEndDate
        } else {
            draftState.startDate = nil
            draftState.endDate = nil
        }

        filterState = draftState
        dismiss()
    }
}
