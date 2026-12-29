import SwiftUI
import SwiftData

struct FavoriteTagsView: View {
    @Environment(AccountStore.self) private var accountStore
    @Environment(UserSettingStore.self) private var settingStore
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.pixivNavigationRouter) private var navigationRouter

    @State private var store: FavoriteTagsStore
    @State private var showTagManagement = false
    @State private var selectedTag: FavoriteTagsTagSelection = .all
    @State private var readFilter: FavoriteTagsReadFilter = .unread
    @State private var session = FavoriteTagsSession()
    @State private var newTagName = ""
    @State private var tagPendingRemoval: FavoriteTagRecord?
    @State private var showOperationError = false
    @State private var operationErrorMessage = ""
    private let allowsAutomaticChecks: Bool

    init(store: FavoriteTagsStore = .shared, allowsAutomaticChecks: Bool = true) {
        _store = State(initialValue: store)
        self.allowsAutomaticChecks = allowsAutomaticChecks
    }

    private var visibleIDs: Set<Int> {
        Set(settingStore.filterIllusts(store.updates.map(\.illust)).lazy
            .filter { $0.visible && !$0.isMuted }
            .map(\.id))
    }

    private var updatesByID: [Int: FavoriteTagUpdate] {
        Dictionary(store.updates.map { ($0.illust.id, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    private var displayedUpdates: [FavoriteTagUpdate] {
        let byID = updatesByID
        let visible = visibleIDs
        return session.projection.ids.compactMap { byID[$0] }
            .filter { visible.contains($0.illust.id) }
    }

    private var displayedIllusts: [Illusts] {
        displayedUpdates.map(\.illust)
    }

    private var unreadCount: Int {
        displayedUpdates.lazy.filter { !$0.isRead && !$0.isHistorical }.count
    }

    private var visibleTagCounts: [String: Int] {
        let visible = visibleIDs
        var counts: [String: Int] = [:]
        for update in store.updates where visible.contains(update.illust.id) && !update.isRead && !update.isHistorical {
            for tagName in update.tagNames {
                counts[tagName, default: 0] += 1
            }
        }
        return counts
    }

    private var isLoggedIn: Bool {
        allowsAutomaticChecks && accountStore.isLoggedIn
    }

    private var activeAccountID: String? {
        isLoggedIn ? accountStore.currentUserId : nil
    }

    private var isInIllustDetail: Bool {
        guard let route = navigationRouter?.path.last else { return false }
        if case .illust = route { return true }
        return false
    }

    private func rebuildProjection() {
        session.projection.reset(
            updates: store.updates,
            selection: selectedTag,
            readFilter: readFilter,
            visibleIDs: visibleIDs
        )
    }

    private func mergeProjection() {
        session.projection.merge(
            updates: store.updates,
            selection: selectedTag,
            readFilter: readFilter,
            visibleIDs: visibleIDs
        )
    }

    private func check(force: Bool) {
        guard !store.isChecking else { return }
        Task {
            await store.checkAll(force: force)
            if !Task.isCancelled {
                if force {
                    rebuildProjection()
                } else {
                    mergeProjection()
                }
            }
        }
    }

    private func refresh() async {
        guard !store.isChecking else { return }
        await store.checkAll(force: true)
        guard !Task.isCancelled else { return }
        rebuildProjection()
    }

    private func recordOperationError(_ error: Error) {
        let description = error.localizedDescription
        operationErrorMessage = description.isEmpty ? String(localized: "操作失败，请稍后重试。") : description
        showOperationError = true
    }

    private func addTag() {
        let name = newTagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            try store.add(tagName: name)
            newTagName = ""
        } catch {
            recordOperationError(error)
        }
    }

    private func removeTag(_ record: FavoriteTagRecord) {
        do {
            try store.remove(tagName: record.tagName)
            if selectedTag == .tag(record.tagName) {
                selectedTag = .all
                rebuildProjection()
            }
        } catch {
            recordOperationError(error)
        }
    }

    private func markDisplayedRead() {
        guard let accountID = activeAccountID else { return }
        do {
            try store.markRead(illustIDs: Set(displayedUpdates.map { $0.illust.id }), accountID: accountID)
        } catch {
            recordOperationError(error)
        }
    }

    @ViewBuilder
    private var checkProgress: some View {
        let remaining = store.favorites.reduce(into: 0) { count, favorite in
            let status = store.status(for: favorite.tagName)
            if !status.isInitialized || status.hasMore || status.errorMessage != nil {
                count += 1
            }
        }
        if store.isChecking {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(String(localized: "正在检查收藏标签"))
                Spacer()
                Button(String(localized: "停止检查")) {
                    store.cancelChecks()
                }
            }
            .font(.caption)
            .padding(.horizontal)
            .padding(.bottom, 8)
        } else if remaining > 0 {
            HStack(spacing: 8) {
                Label(String(localized: "还有 \(remaining) 个标签待完成检查"), systemImage: "clock")
                Spacer()
                Button(String(localized: "继续检查")) {
                    check(force: true)
                }
            }
            .font(.caption)
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }

    private var updatesContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Menu {
                    Picker(String(localized: "收藏标签"), selection: $selectedTag) {
                        Text(String(localized: "全部标签"))
                            .tag(FavoriteTagsTagSelection.all)
                        ForEach(store.favorites) { record in
                            Text(displayTagName(record.tagName))
                                .tag(FavoriteTagsTagSelection.tag(record.tagName))
                        }
                    }
                } label: {
                    filterLabel(title: selectedTagTitle, systemImage: "tag")
                }
                .accessibilityLabel(String(localized: "收藏标签"))
                .accessibilityValue(selectedTagTitle)

                Spacer(minLength: 0)

                Menu {
                    Picker(String(localized: "作品状态"), selection: $readFilter) {
                        Text(String(localized: "待看")).tag(FavoriteTagsReadFilter.unread)
                        Text(String(localized: "全部")).tag(FavoriteTagsReadFilter.all)
                    }
                    if !displayedUpdates.isEmpty {
                        Divider()
                        Button {
                            markDisplayedRead()
                        } label: {
                            Label(String(localized: "标记当前为已看"), systemImage: "checkmark.circle")
                        }
                    }
                } label: {
                    filterLabel(
                        title: readFilter == .unread ? String(localized: "待看") : String(localized: "全部"),
                        count: readFilter == .unread ? unreadCount : nil
                    )
                }
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel(String(localized: "作品状态"))
                .accessibilityValue(readFilter == .unread ? String(localized: "待看") : String(localized: "全部"))
            }
            .buttonStyle(.bordered)
            .tint(.primary)
            .menuIndicator(.hidden)
            .padding(.horizontal)
            .padding(.vertical, 10)

            checkProgress

            if store.error != nil {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(String(localized: "部分标签检查失败，请重试。"))
                    Spacer()
                    Button(String(localized: "重试全部标签")) {
                        check(force: true)
                    }
                }
                .font(.caption)
                .foregroundStyle(.red)
                .padding(.horizontal)
                .padding(.bottom, 8)
            }

            if displayedUpdates.isEmpty {
                let hasUpdates = !store.updates.isEmpty
                let hasFavorites = !store.favorites.isEmpty
                FavoriteTagsEmptyView(
                    systemImage: hasUpdates ? "checkmark.circle" : "tag.slash",
                    title: hasUpdates
                        ? String(localized: "已看完当前作品")
                        : (hasFavorites ? String(localized: "等待首次追踪") : String(localized: "还没有标签作品")),
                    message: hasUpdates
                        ? String(localized: "切换到全部查看已获取作品")
                        : (hasFavorites
                            ? String(localized: "首次检查成功后，新作品会出现在待看列表")
                            : String(localized: "添加收藏标签后，作品会显示在这里")),
                    actionTitle: hasUpdates && readFilter == .unread ? String(localized: "查看全部") : nil,
                    action: hasUpdates && readFilter == .unread ? { readFilter = .all } : nil
                )
            } else {
                FeedScrollView(refresh: refresh) { metrics in
                    WaterfallGrid(
                        data: displayedUpdates,
                        metrics: metrics,
                        aspectRatio: { $0.illust.safeAspectRatio }
                    ) { update, width, _ in
                        favoriteTagCard(update: update, columnWidth: width)
                    }
                    .padding(.horizontal, metrics.horizontalInset)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(String(localized: "标签管理")) {
                    showTagManagement = true
                }
            }
            #if os(iOS)
            if #available(iOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
            #endif
            ToolbarItem(placement: .primaryAction) {
                if store.isChecking {
                    Button {
                        store.cancelChecks()
                    } label: {
                        Label(String(localized: "停止检查"), systemImage: "stop.circle")
                    }
                } else {
                    Button {
                        check(force: true)
                    } label: {
                        Label(String(localized: "检查全部标签"), systemImage: "arrow.clockwise")
                    }
                }
            }
        }
    }

    private func filterLabel(title: String, systemImage: String? = nil, count: Int? = nil) -> some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .accessibilityHidden(true)
            }
            Text(title)
                .lineLimit(1)
                .truncationMode(.tail)
            if let count {
                Text(String(count))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(String(localized: "待看数量"))
            }
            Image(systemName: "chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize()
                .accessibilityHidden(true)
        }
        .foregroundStyle(.primary)
        .frame(minWidth: 24, minHeight: 36)
        .contentShape(Rectangle())
    }

    private var selectedTagTitle: String {
        switch selectedTag {
        case .all:
            return String(localized: "全部标签")
        case .tag(let name):
            return displayTagName(name)
        }
    }

    private func displayTagName(_ tagName: String) -> String {
        guard let translation = TagTranslationService.shared.getDisplayTranslation(for: tagName, officialTranslation: nil),
              !translation.isEmpty,
              translation.compare(tagName, options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame else {
            return tagName
        }
        return "\(tagName) · \(translation)"
    }

    private var tagsContent: some View {
        let counts = visibleTagCounts
        return List {
            SwiftUI.Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField(String(localized: "输入 Pixiv 原始标签名称"), text: $newTagName)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .onSubmit(addTag)
                        Button(String(localized: "添加"), action: addTag)
                            .disabled(newTagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Text(String(localized: "请输入原始标签；别名和译名不会自动转换。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            SwiftUI.Section(String(localized: "已收藏标签")) {
                if store.favorites.isEmpty {
                    Text(String(localized: "还没有收藏标签"))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.favorites) { record in
                        favoriteTagRow(record, visibleCount: counts[record.tagName, default: 0])
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    tagPendingRemoval = record
                                } label: {
                                    Label(String(localized: "取消收藏"), systemImage: "trash")
                                }
                            }
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
        .confirmationDialog(
            String(localized: "取消收藏标签？"),
            isPresented: Binding(
                get: { tagPendingRemoval != nil },
                set: { if !$0 { tagPendingRemoval = nil } }
            ),
            presenting: tagPendingRemoval
        ) { record in
            Button(String(localized: "取消收藏"), role: .destructive) {
                removeTag(record)
                tagPendingRemoval = nil
            }
            Button(String(localized: "取消"), role: .cancel) {
                tagPendingRemoval = nil
            }
        } message: { _ in
            Text(String(localized: "删除后将移除该标签关联的作品和检查进度。"))
        }
    }

    private func favoriteTagRow(_ record: FavoriteTagRecord, visibleCount: Int) -> some View {
        let status = store.status(for: record.tagName)
        return HStack(spacing: 12) {
            Button {
                selectedTag = .tag(record.tagName)
                readFilter = .unread
                showTagManagement = false
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "tag")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Text(displayTagName(record.tagName))
                            Text(String(visibleCount))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let date = status.lastCheckedAt {
                            HStack(spacing: 4) {
                                Text(String(localized: "上次检查"))
                                Text(date, style: .relative)
                            }
                        } else {
                            Text(String(localized: "等待首次检查"))
                        }
                        Text(statusText(status))
                            .font(.caption2)
                            .foregroundStyle(status.errorMessage == nil ? Color.secondary : Color.red)
                        if let errorMessage = status.errorMessage {
                            Text(errorMessage)
                                .font(.caption2)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
            if status.isChecking {
                ProgressView()
            } else {
                Button {
                    check(force: true)
                } label: {
                    Image(systemName: status.errorMessage == nil ? "arrow.clockwise" : "exclamationmark.triangle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(checkActionLabel(status))
            }
        }
    }

    private func checkActionLabel(_ status: FavoriteTagCheckStatus) -> String {
        if status.hasMore { return String(localized: "继续检查全部标签") }
        return status.errorMessage == nil ? String(localized: "检查全部标签") : String(localized: "重试全部标签")
    }

    private func statusText(_ status: FavoriteTagCheckStatus) -> String {
        if status.isChecking { return String(localized: "检查中") }
        if status.errorMessage != nil { return String(localized: "检查失败") }
        if !status.isInitialized { return String(localized: "待初始化") }
        if status.hasMore { return String(localized: "未完成，可继续检查") }
        return String(localized: "已完成")
    }

    private func favoriteTagCard(update: FavoriteTagUpdate, columnWidth: CGFloat) -> some View {
        IllustDetailNavigationLink(
            illust: update.illust,
            context: displayedIllusts,
            contextProvider: { displayedIllusts }
        ) {
            VStack(alignment: .leading, spacing: 4) {
                IllustCard(
                    illust: update.illust,
                    columnWidth: columnWidth,
                    feedPreviewQuality: settingStore.userSetting.feedPreviewQuality,
                    shouldBlur: settingStore.userSetting.shouldBlurIllust(update.illust),
                    accentColor: themeManager.currentColor
                )
                HStack(alignment: .top, spacing: 4) {
                    Text(update.tagNames.map(displayTagName).joined(separator: ", "))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if update.isRead {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityLabel(String(localized: "已看"))
                    } else if update.isHistorical {
                        Text(String(localized: "历史作品"))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(String(localized: "待看"))
                            .foregroundStyle(.tint)
                    }
                }
                .font(.caption2)
            }
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        Group {
            if isLoggedIn || !store.updates.isEmpty {
                updatesContent
            } else {
                FavoriteTagsEmptyView(
                    systemImage: "person.crop.circle.badge.questionmark",
                    title: String(localized: "登录后管理收藏标签"),
                    message: String(localized: "登录后即可同步标签、检查新作品并查看离线缓存")
                )
            }
        }
        .navigationTitle(String(localized: "收藏标签"))
        .navigationDestination(isPresented: $showTagManagement) {
            tagsContent
                .navigationTitle(String(localized: "标签管理"))
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        if store.isChecking {
                            Button {
                                store.cancelChecks()
                            } label: {
                                Label(String(localized: "停止检查"), systemImage: "stop.circle")
                            }
                        }
                    }
                }
                .alert(String(localized: "操作失败"), isPresented: $showOperationError) {
                    Button(String(localized: "确定"), role: .cancel) {}
                } message: {
                    Text(operationErrorMessage)
                }
        }
        .onChange(of: selectedTag) { _, _ in rebuildProjection() }
        .onChange(of: readFilter) { _, _ in rebuildProjection() }
        .onChange(of: store.revision) { _, _ in mergeProjection() }
        .onChange(of: store.favorites) { _, favorites in
            if case .tag(let name) = selectedTag,
               !favorites.contains(where: { $0.tagName == name }) {
                selectedTag = .all
            }
            rebuildProjection()
        }
        .onFilterSettingsChange(from: settingStore, perform: rebuildProjection)
        .onDisappear {
            guard !isInIllustDetail, !showTagManagement else { return }
            session.invalidate()
        }
        .alert(
            String(localized: "操作失败"),
            isPresented: Binding(
                get: { showOperationError && !showTagManagement },
                set: { showOperationError = $0 }
            )
        ) {
            Button(String(localized: "确定"), role: .cancel) {}
        } message: {
            Text(operationErrorMessage)
        }
        .task(id: accountStore.accountGeneration) {
            let generation = accountStore.accountGeneration
            guard session.accountGeneration != generation else { return }
            store.activate(accountID: activeAccountID)
            guard session.begin(
                generation: generation,
                updates: store.updates,
                selection: selectedTag,
                readFilter: readFilter,
                visibleIDs: visibleIDs
            ) else { return }
            guard allowsAutomaticChecks, activeAccountID != nil else { return }
            await store.checkAll(force: false)
            guard !Task.isCancelled, generation == accountStore.accountGeneration else { return }
            mergeProjection()
        }
    }
}

private struct FavoriteTagsEmptyView: View {
    let systemImage: String
    let title: String
    let message: String
    let actionTitle: String?
    let action: (() -> Void)?

    init(
        systemImage: String,
        title: String,
        message: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: systemImage)
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

@MainActor
private final class FavoriteTagsPreviewAuth: AuthSessionProtocol {
    var currentUserId: String { "guest" }
    var accountGeneration: UInt { 0 }
    var isLoggedIn: Bool { false }
    var isWebLoggedIn: Bool { false }
    var hasAjaxSession: Bool { false }
    var webSessionGeneration: UInt { 0 }
    func markWebSessionExpired(generation: UInt) {}
}

#Preview("Favorite tags") {
    let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
    if let container = try? ModelContainer(
        for: FavoriteTagPersist.self,
        FavoriteTagCheckPersist.self,
        FavoriteTagIllustPersist.self,
        configurations: configuration
    ) {
        let store = FavoriteTagsStore(
            authSession: FavoriteTagsPreviewAuth(),
            context: ModelContext(container),
            observesAccountChanges: false
        )
        FavoriteTagsView(store: store, allowsAutomaticChecks: false)
            .environment(AccountStore.shared)
            .environment(UserSettingStore.shared)
            .environment(ThemeManager.shared)
            .environment(BookmarkActionService.shared)
    } else {
        FavoriteTagsView(allowsAutomaticChecks: false)
            .environment(AccountStore.shared)
            .environment(UserSettingStore.shared)
            .environment(ThemeManager.shared)
            .environment(BookmarkActionService.shared)
    }
}
