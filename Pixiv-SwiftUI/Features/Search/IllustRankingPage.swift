import SwiftUI

struct IllustRankingPage: View {
    @Environment(IllustStore.self) var store
    var initialMode: IllustRankingMode?
    @State private var selectedMode: IllustRankingMode = .day
    @State private var hasInitializedMode = false
    @State private var selectedDate = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
    @State private var usesLatestDate = true
    @State private var pager = FeedPagination<String>()
    @State private var rankingResults: [Illusts] = []
    @State private var showProfilePanel = false
    @Environment(UserSettingStore.self) var settingStore
    @Environment(AccountStore.self) var accountStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.pixivNavigationRouter) private var navigationRouter
    @State private var filteredIllusts: [Illusts] = []
    @State private var blurredIDs = Set<Int>()

    private var rankingModes: [IllustRankingMode] {
        settingStore.enabledIllustRankingModes
    }

    private var illusts: [Illusts] {
        rankingResults
    }

    private var nextUrl: String? {
        pager.next
    }

    private var currentFilteredIllusts: [Illusts] {
        settingStore.filterIllusts(illusts)
    }

    private func recalculateFilteredIllusts() {
        filteredIllusts = currentFilteredIllusts
        blurredIDs = Set(filteredIllusts.lazy.filter { settingStore.userSetting.shouldBlurIllust($0) }.map(\.id))
    }

    private var latestDisplayDate: Date {
        Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
    }

    private var rankingRequestDate: Date? {
        usesLatestDate ? nil : selectedDate
    }

    private var dateSelection: Binding<Date> {
        Binding(
            get: { usesLatestDate ? latestDisplayDate : selectedDate },
            set: { newValue in
                selectedDate = newValue
                usesLatestDate = false
            }
        )
    }

    private var modeAndDateRow: some View {
        HStack(spacing: 12) {
            // Menu-style picker for ranking mode (auto-adopts Liquid Glass on iOS 26+)
            Picker(String(localized: "排行模式"), selection: $selectedMode) {
                ForEach(rankingModes) { mode in
                    Text(verbatim: mode.title)
                        .tag(mode)
                }
            }
            .pickerStyle(.menu)

            Spacer()

            // Date controls
            HStack(spacing: 6) {
                if !usesLatestDate {
                    Button(String(localized: "重置")) {
                        usesLatestDate = true
                        Task {
                            await loadRankings(forceRefresh: true)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.subheadline)
                    .foregroundColor(.accentColor)
                }

                DatePicker(
                    "",
                    selection: dateSelection,
                    in: ...Date(),
                    displayedComponents: .date
                )
                .labelsHidden()
                #if os(macOS)
                .controlSize(.small)
                #endif
            }
        }
    }

    private var skeletonItemCount: Int {
        #if os(macOS)
        32
        #else
        12
        #endif
    }

    private func syncSelectedModeIfNeeded() -> Bool {
        guard let firstMode = rankingModes.first else {
            return false
        }

        guard !rankingModes.contains(selectedMode) else {
            return false
        }

        selectedMode = firstMode
        return true
    }

    private func loadRankings(forceRefresh: Bool = false) async {
        guard !rankingModes.isEmpty, !syncSelectedModeIfNeeded() else { return }
        let token = pager.beginRefresh()
        let mode = selectedMode
        let date = rankingRequestDate
        let account = accountStore.accountGeneration
        do {
            let result = try await store.fetchRankingPage(mode: mode, date: date, forceRefresh: forceRefresh)
            guard pager.isCurrent(token), mode == selectedMode, date == rankingRequestDate, account == accountStore.accountGeneration else { return }
            rankingResults = result.illusts.uniqueFeedItems()
            store.cacheRankingPage(result, mode: mode, date: date)
            pager.succeed(token, next: result.nextUrl, added: rankingResults.count)
        } catch {
            guard pager.isCurrent(token), mode == selectedMode, date == rankingRequestDate, account == accountStore.accountGeneration else { return }
            pager.fail(token, error: error)
        }
    }

    private func loadMore(manual: Bool = false) async {
        guard let url = pager.next, let token = pager.beginAppend(manual: manual) else { return }
        let mode = selectedMode
        let date = rankingRequestDate
        let account = accountStore.accountGeneration
        do {
            let result = try await store.fetchRankingPage(mode: mode, date: date, url: url)
            guard pager.isCurrent(token), mode == selectedMode, date == rankingRequestDate, account == accountStore.accountGeneration else { return }
            var seen = Set(rankingResults.map(\.id))
            let added = result.illusts.filter { seen.insert($0.id).inserted }
            rankingResults.append(contentsOf: added)
            pager.succeed(token, next: result.nextUrl, added: added.count)
        } catch {
            guard pager.isCurrent(token), mode == selectedMode, date == rankingRequestDate, account == accountStore.accountGeneration else { return }
            pager.fail(token, error: error)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let metrics = GridMetrics(containerWidth: proxy.size.width, userSetting: settingStore.userSetting)
            let dynamicColumnCount = metrics.columnCount
            let waterfallWidth = metrics.contentWidth

            ScrollView {
                VStack(spacing: 0) {
                    modeAndDateRow
                        .onFilterSettingsChange(from: settingStore, perform: recalculateFilteredIllusts)
                        .padding()

                    if illusts.isEmpty && pager.isLoading {
                        SkeletonIllustWaterfallGrid(
                            columnCount: dynamicColumnCount,
                            itemCount: skeletonItemCount,
                            width: waterfallWidth
                        )
                        .padding(.horizontal, 12)
                        .frame(minHeight: 400)
                        .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                    } else if illusts.isEmpty {
                        VStack(spacing: 16) {
                            Image(systemName: "photo.badge.exclamationmark")
                                .font(.system(size: 48))
                                .foregroundColor(.gray)
                            Text(String(localized: "没有排行数据"))
                                .foregroundColor(.gray)
                        }
                        .frame(maxWidth: .infinity, maxHeight: 200)
                    } else {
                        IllustFeedGrid(items: filteredIllusts, metrics: metrics, expiration: DefaultCacheExpiration.recommend,
                                       contextProvider: { currentFilteredIllusts }, hasMore: { nextUrl != nil },
                                       loadMore: { await loadMore() }, shouldBlur: { blurredIDs.contains($0.id) })

                    }
                    FeedFooter(pager: pager, count: filteredIllusts.count) { manual in
                        if pager.failedRefresh || pager.next == nil { await loadRankings(forceRefresh: true) } else { await loadMore(manual: manual) }
                    }
                }
            }
            .feedRefreshable { await loadRankings(forceRefresh: true) }
            .illustDetailNavigationSourceScope()
            .navigationTitle(String(localized: "插画排行"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
            .task {
                guard !pager.hasLoaded, !pager.isLoading, pager.error == nil else { return }
                await loadRankings()
            }
            .toolbar {
                #if os(iOS)
                ToolbarItem {
                    ProfileButton(accountStore: accountStore, isPresented: $showProfilePanel)
                }
                .hideSharedBackgroundIfAvailable()
                #endif
            }
            .background {
                Button("") {
                    Task {
                        await loadRankings(forceRefresh: true)
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
                .hidden()
            }
            #if os(iOS)
            .sheet(isPresented: $showProfilePanel.preservingSheetPresentation(while: scenePhase)) {
                ProfilePanelView(
                    accountStore: accountStore,
                    isPresented: $showProfilePanel,
                    parentNavigationRouter: navigationRouter
                )
            }
            #endif
            .onChange(of: selectedMode) { _, _ in
                pager.reset()
                rankingResults = []
                Task {
                    await loadRankings()
                }
            }
            .onChange(of: selectedDate) { _, _ in
                pager.reset()
                rankingResults = []
                Task {
                    await loadRankings(forceRefresh: true)
                }
            }
            .onChange(of: accountStore.accountGeneration) { _, _ in
                pager.reset()
                rankingResults = []
                navigationRouter?.popToRoot()
                Task {
                    await loadRankings(forceRefresh: true)
                }
            }
            .onChange(of: settingStore.userSetting.enabledIllustRankingModes) { _, _ in
                if syncSelectedModeIfNeeded() {
                    return
                }

                Task {
                    await loadRankings()
                }
            }
            .onChange(of: illusts) { _, _ in
                recalculateFilteredIllusts()
            }
            .onReceive(NotificationCenter.default.publisher(for: .refreshCurrentPage)) { _ in
                Task {
                    await loadRankings(forceRefresh: true)
                }
            }
            .onAppear {
                recalculateFilteredIllusts()
                if !hasInitializedMode {
                    hasInitializedMode = true
                    if let initialMode = initialMode, rankingModes.contains(initialMode) {
                        selectedMode = initialMode
                    } else {
                        _ = syncSelectedModeIfNeeded()
                    }
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        IllustRankingPage()
    }
}
