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
    @State private var pendingSelectedTag: TagCustomizationTarget?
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
            .sorted { $0.tagName.localizedStandardCompare($1.tagName) == .orderedAscending }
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
                ContentUnavailableView(
                    String(localized: "暂无自定义标签"),
                    systemImage: "tag",
                    description: Text(String(localized: "添加自定义译文或别名后，会显示在这里。"))
                )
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
                            Button(String(localized: "清除自定义译文"), systemImage: "character.book.closed") {
                                clearTranslations(record)
                            }
                            Button(String(localized: "清除所有别名"), systemImage: "link") {
                                clearAliases(record)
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
        .sheet(isPresented: $showingSelector, onDismiss: {
            if let pendingSelectedTag {
                editingTag = pendingSelectedTag
                self.pendingSelectedTag = nil
            }
        }) {
            TagCustomizationTagSelector { target in
                pendingSelectedTag = target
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
                selection.subtract(pendingDeleteNames)
                pendingDeleteNames.removeAll()
            }
            Button(String(localized: "取消"), role: .cancel) { }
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
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var deletionConfirmationMessage: String {
        if pendingDeleteNames.count == 1, let name = pendingDeleteNames.first {
            return String(localized: "确认删除“\(name)”的自定义记录？")
        }
        return String(localized: "确认删除选中的 \(pendingDeleteNames.count) 条自定义记录？")
    }

    private func requestDelete(_ names: Set<String>) {
        guard !names.isEmpty else { return }
        pendingDeleteNames = names
        showingDeleteConfirmation = true
    }

    private func clearTranslations(_ record: TagCustomizationRecord) {
        save(record: record, translations: [:], aliases: record.aliases)
    }

    private func clearAliases(_ record: TagCustomizationRecord) {
        save(record: record, translations: record.customTranslations, aliases: [])
    }

    private func save(
        record: TagCustomizationRecord,
        translations: [String: String],
        aliases: [String]
    ) {
        do {
            try store.save(tagName: record.tagName, customTranslations: translations, aliases: aliases)
        } catch {
            operationError = error.localizedDescription
        }
    }

    private func remove(names: Set<String>) {
        do {
            try store.remove(tagNames: names)
        } catch {
            operationError = error.localizedDescription
        }
    }
}

@MainActor
private struct TagCustomizationTagSelector: View {
    let onSelect: (TagCustomizationTarget) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var suggestions: [UnifiedSearchSuggestion] = []
    @State private var isLoading = false

    private func select(_ target: TagCustomizationTarget) {
        onSelect(target)
        dismiss()
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField(String(localized: "输入标签名称"), text: $query)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                } footer: {
                    Text(String(localized: "别名不能以短横线开头；可直接输入原始标签，或从建议中选择。"))
                }

                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, alignment: .center)
                }

                if !suggestions.isEmpty {
                    Section(String(localized: "搜索建议")) {
                        ForEach(suggestions, id: \.tagName) { suggestion in
                            Button {
                                select(TagCustomizationTarget(
                                    tagName: suggestion.tagName,
                                    officialTranslation: suggestion.officialTranslation
                                ))
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(suggestion.tagName)
                                        .foregroundStyle(.primary)
                                    if let translation = suggestion.displayTranslation, !translation.isEmpty {
                                        Text(translation)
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
                        Button {
                            let input = query.trimmingCharacters(in: .whitespacesAndNewlines)
                            let canonical = TagTranslationService.shared.canonicalTag(matching: input) ?? input
                            select(TagCustomizationTarget(tagName: canonical))
                        } label: {
                            Label(String(localized: "使用“\(query)”作为原始标签"), systemImage: "plus.circle")
                        }
                    }
                }
            }
            .navigationTitle(String(localized: "选择标签"))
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
                guard !Task.isCancelled, query.trimmingCharacters(in: .whitespacesAndNewlines) == input else {
                    return
                }
                suggestions = fetchedSuggestions
                isLoading = false
            }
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
    TagCustomizationTagSelector { _ in }
}
