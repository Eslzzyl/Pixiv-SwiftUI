import SwiftUI

@MainActor
struct TagCustomizationSettingsView: View {
    private enum Filter: String, CaseIterable, Identifiable {
        case all
        case translations
        case aliases

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return String(localized: "全部")
            case .translations: return String(localized: "自定义译文")
            case .aliases: return String(localized: "别名")
            }
        }
    }

    @State private var query = ""
    @State private var filter: Filter = .all
    @State private var selection: Set<String> = []
    @State private var editingTag: TagCustomizationTarget?
    @State private var showingSelector = false
    @State private var showingDeleteConfirmation = false
    @State private var pendingDeleteNames: Set<String> = []
    @State private var operationError: String?

    private var store: TagCustomizationStore { .shared }

    private var filteredRecords: [TagCustomizationRecord] {
        let normalizedQuery = TagCustomizationStore.normalized(query)
        return store.records
            .filter { record in
                switch filter {
                case .all:
                    return true
                case .translations:
                    return record.customTranslations.values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                case .aliases:
                    return !record.aliases.isEmpty
                }
            }
            .filter { record in
                guard !normalizedQuery.isEmpty else { return true }
                if TagCustomizationStore.normalized(record.tagName).contains(normalizedQuery) {
                    return true
                }
                if record.aliases.contains(where: { TagCustomizationStore.normalized($0).contains(normalizedQuery) }) {
                    return true
                }
                return record.customTranslations.values.contains {
                    TagCustomizationStore.normalized($0).contains(normalizedQuery)
                }
            }
    }

    var body: some View {
        List(selection: $selection) {
            if let storeError = store.error {
                Section {
                    Label(storeError.localizedDescription, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                    Button(String(localized: "重新加载")) {
                        store.reload()
                    }
                } header: {
                    Text(String(localized: "数据读取失败"))
                }
            }

            if filteredRecords.isEmpty {
                if store.error == nil {
                    emptyContent
                }
            } else {
                Section {
                    ForEach(filteredRecords) { record in
                        Button {
                            editingTag = TagCustomizationTarget(tagName: record.tagName)
                        } label: {
                            recordRow(record)
                        }
                        .buttonStyle(.plain)
                        .tag(record.tagName)
                        .contextMenu {
                            Button(String(localized: "编辑"), systemImage: "pencil") {
                                editingTag = TagCustomizationTarget(tagName: record.tagName)
                            }
                            Button(String(localized: "删除"), systemImage: "trash", role: .destructive) {
                                requestDelete([record.tagName])
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(String(localized: "删除"), role: .destructive) {
                                requestDelete([record.tagName])
                            }
                        }
                    }
                    .onDelete { offsets in
                        let names = offsets.map { filteredRecords[$0].tagName }
                        requestDelete(Set(names))
                    }
                } footer: {
                    Text(String(localized: "个人标签与别名会应用于此设备上的所有账号。"))
                }
            }
        }
        .searchable(text: $query, prompt: String(localized: "搜索标签、译文或别名"))
        .navigationTitle(String(localized: "标签与别名"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .automatic) {
                EditButton()
                    .tint(.primary)
            }
            #endif
            ToolbarItemGroup(placement: .primaryAction) {
                if !selection.isEmpty {
                    Button(String(localized: "删除"), systemImage: "trash", role: .destructive) {
                        requestDelete(selection)
                    }
                }
                Button(String(localized: "添加"), systemImage: "plus") {
                    showingSelector = true
                }
                .tint(.primary)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker(String(localized: "筛选"), selection: $filter) {
                ForEach(Filter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .onChange(of: query) { _, _ in selection.removeAll() }
        .onChange(of: filter) { _, _ in selection.removeAll() }
        .sheet(isPresented: $showingSelector) {
            NavigationStack {
                TagCustomizationTagSelector {
                    showingSelector = false
                }
            }
        }
        .sheet(item: $editingTag) { target in
            NavigationStack {
                TagCustomizationEditor(
                    tagName: target.tagName,
                    officialTranslation: target.officialTranslation
                )
            }
        }
        .confirmationDialog(
            deletionConfirmationMessage,
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(localized: "删除"), role: .destructive) {
                remove(names: pendingDeleteNames)
            }
            Button(String(localized: "取消"), role: .cancel) { }
        } message: {
            Text(deletionScopeDescription)
        }
        .alert(
            String(localized: "操作失败"),
            isPresented: Binding(
                get: { operationError != nil },
                set: { if !$0 { operationError = nil } }
            )
        ) {
            Button(String(localized: "确定"), role: .cancel) { operationError = nil }
        } message: {
            Text(operationError ?? "")
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 620, minHeight: 420)
        #endif
    }

    @ViewBuilder
    private var emptyContent: some View {
        if store.records.isEmpty {
            ContentUnavailableView {
                Label(String(localized: "暂无自定义标签"), systemImage: "tag")
            } description: {
                Text(String(localized: "添加自定义译文或别名后，会显示在这里。"))
            } actions: {
                Button(String(localized: "添加标签")) {
                    showingSelector = true
                }
            }
        } else if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView {
                Label(String(localized: "没有找到结果"), systemImage: "magnifyingglass")
            } description: {
                Text(query)
            } actions: {
                Button(String(localized: "清除")) {
                    query = ""
                }
            }
        } else {
            ContentUnavailableView {
                Label(String(localized: "没有可显示的结果"), systemImage: "line.3.horizontal.decrease")
            } description: {
                Text(filter.title)
            } actions: {
                Button(String(localized: "查看全部")) {
                    filter = .all
                }
            }
        }
    }

    private func searchMatch(for record: TagCustomizationRecord) -> (text: String, symbol: String)? {
        let normalizedQuery = TagCustomizationStore.normalized(query)
        guard !normalizedQuery.isEmpty else { return nil }
        if let alias = record.aliases.first(where: {
            TagCustomizationStore.normalized($0).contains(normalizedQuery)
        }) {
            return (String(localized: "别名") + "：" + alias, "link")
        }
        let currentLanguageID = TagCustomizationStore.currentLanguageID
        let languageIDs = record.customTranslations.keys.sorted {
            if $0 == currentLanguageID { return $1 != currentLanguageID }
            if $1 == currentLanguageID { return false }
            return $0 < $1
        }
        for languageID in languageIDs {
            guard let translation = record.customTranslations[languageID],
                  TagCustomizationStore.normalized(translation).contains(normalizedQuery) else { continue }
            let languageName = Locale.current.localizedString(forIdentifier: languageID) ?? languageID
            return (languageName + "：" + translation, "character.book.closed")
        }
        return nil
    }

    private func recordRow(_ record: TagCustomizationRecord) -> some View {
        let currentTranslation = record.customTranslations[TagCustomizationStore.currentLanguageID]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let otherLanguageCount = record.customTranslations.keys.filter {
            $0 != TagCustomizationStore.currentLanguageID && !(record.customTranslations[$0] ?? "").isEmpty
        }.count

        return VStack(alignment: .leading, spacing: 4) {
            Text(record.tagName)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .textSelection(.enabled)

            if let match = searchMatch(for: record) {
                Label(match.text, systemImage: match.symbol)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                if !record.aliases.isEmpty {
                    Label(record.aliases.joined(separator: "、"), systemImage: "link")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let currentTranslation, !currentTranslation.isEmpty {
                    Label(currentTranslation, systemImage: "character.book.closed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if otherLanguageCount > 0 {
                    Label(
                        String(localized: "其他语言自定义译文 \(otherLanguageCount) 种"),
                        systemImage: "character.book.closed"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var deletionConfirmationMessage: String {
        if pendingDeleteNames.count == 1, let name = pendingDeleteNames.first {
            return String(localized: "确认删除“\(name)”的自定义记录？")
        }
        return String(localized: "确认删除选中的 \(pendingDeleteNames.count) 条自定义记录？")
    }

    private var deletionScopeDescription: String {
        let records = store.records.filter { pendingDeleteNames.contains($0.tagName) }
        let languages = Set(records.flatMap { $0.customTranslations.keys }).sorted()
            .map { Locale.current.localizedString(forIdentifier: $0) ?? $0 }
        var descriptions: [String] = []
        if !languages.isEmpty {
            descriptions.append(String(localized: "清除自定义译文") + "（" + languages.joined(separator: "、") + "）")
        }
        if records.contains(where: { !$0.aliases.isEmpty }) {
            descriptions.append(String(localized: "清除所有别名"))
        }
        return descriptions.joined(separator: "\n")
    }

    private func requestDelete(_ names: Set<String>) {
        guard !names.isEmpty else { return }
        pendingDeleteNames = names
        showingDeleteConfirmation = true
    }

    private func remove(names: Set<String>) {
        do {
            try store.remove(tagNames: names)
            selection.subtract(names)
            pendingDeleteNames.removeAll()
        } catch {
            operationError = error.localizedDescription
        }
    }
}

@MainActor
private struct TagCustomizationTagSelector: View {
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var suggestions: [UnifiedSearchSuggestion] = []
    @State private var isLoading = false

    private var manualTarget: TagCustomizationTarget {
        let input = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonical = TagTranslationService.shared.canonicalTag(matching: input) ?? input
        return TagCustomizationTarget(tagName: canonical)
    }

    private func editor(for target: TagCustomizationTarget) -> some View {
        TagCustomizationEditor(
            tagName: target.tagName,
            officialTranslation: target.officialTranslation,
            onSaved: onSaved
        )
    }

    var body: some View {
        List {
            Section {
                TextField(String(localized: "输入 Pixiv 原始标签名称"), text: $query)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "请输入 Pixiv 原始标签"))
                    Text(verbatim: "ファンタジー → " + (TagTranslationService.shared.bundledTranslation(for: "ファンタジー") ?? "Fantasy"))
                }
            }

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            if !suggestions.isEmpty {
                Section(String(localized: "搜索建议")) {
                    ForEach(suggestions, id: \.tagName) { suggestion in
                        NavigationLink(value: TagCustomizationTarget(
                            tagName: suggestion.tagName,
                            officialTranslation: suggestion.officialTranslation
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(suggestion.tagName)
                                    .foregroundStyle(.primary)
                                if let translation = suggestion.displayTranslation, !translation.isEmpty {
                                    Text(translation)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if let alias = suggestion.matchedAlias {
                                    Text(String(localized: "匹配：\(alias)"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section {
                    NavigationLink(value: manualTarget) {
                        Label(String(localized: "使用“\(manualTarget.tagName)”作为原始标签"), systemImage: "plus.circle")
                    }
                }
            }
        }
        .navigationTitle(String(localized: "选择标签"))
        .navigationDestination(for: TagCustomizationTarget.self) { target in
            editor(for: target)
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(String(localized: "取消")) {
                    dismiss()
                }
            }
        }
        .onChange(of: query) { _, _ in
            suggestions = []
            isLoading = false
        }
        .task(id: query) {
            let input = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !input.isEmpty else {
                suggestions = []
                isLoading = false
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }

            let localSuggestions = TagTranslationService.shared.searchTags(query: input)
            guard !Task.isCancelled, query.trimmingCharacters(in: .whitespacesAndNewlines) == input else { return }
            suggestions = localSuggestions
            isLoading = true

            let fetchedSuggestions = await SearchSuggestionManager.shared.fetchSuggestions(query: input, limit: 20)
            guard !Task.isCancelled, query.trimmingCharacters(in: .whitespacesAndNewlines) == input else { return }
            suggestions = fetchedSuggestions
            isLoading = false
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }
}

#Preview {
    NavigationStack {
        TagCustomizationSettingsView()
    }
}

#Preview("Tag selector") {
    NavigationStack {
        TagCustomizationTagSelector {}
    }
}
