import SwiftUI

@MainActor
struct TagCustomizationEditor: View {
    private struct Language: Identifiable {
        let id: String
        let name: String
    }

    private static let languages = [
        Language(id: "zh-Hans", name: "简体中文"),
        Language(id: "zh-Hant", name: "繁體中文"),
        Language(id: "ja", name: "日本語"),
        Language(id: "en", name: "English")
    ]

    private struct AliasDraft: Identifiable, Equatable {
        let id: UUID
        var value: String

        init(id: UUID = UUID(), value: String) {
            self.id = id
            self.value = value
        }
    }

    let tagName: String
    let officialTranslation: String?

    @Environment(\.dismiss) private var dismiss
    @State private var translations: [String: String]
    @State private var selectedLanguageID = TagCustomizationStore.currentLanguageID
    @State private var aliases: [AliasDraft]
    @State private var showingDiscardConfirmation = false
    @State private var validationMessage: String?
    @State private var saveError: String?

    private var store: TagCustomizationStore { .shared }
    private var userSettingStore: UserSettingStore { .shared }
    private var originalTranslations: [String: String]
    private var originalAliases: [String]

    init(tagName: String, officialTranslation: String? = nil) {
        self.tagName = tagName
        self.officialTranslation = officialTranslation
        let record = TagCustomizationStore.shared.record(for: tagName)
        let initialTranslations = record?.customTranslations ?? [:]
        let initialAliases = record?.aliases ?? []
        self._translations = State(initialValue: initialTranslations)
        self._aliases = State(initialValue: initialAliases.map { AliasDraft(value: $0) })
        self.originalTranslations = initialTranslations
        self.originalAliases = initialAliases
    }

    private var hasChanges: Bool {
        translations != originalTranslations || aliases.map(\.value) != originalAliases
    }

    private var bundledTranslation: String? {
        TagTranslationService.shared.bundledTranslation(for: tagName)
    }

    private var currentModeUsesCustom: Bool {
        userSettingStore.userSetting.tagTranslationDisplayMode == 2
    }

    private var conflictWarnings: [String] {
        var warnings: [String] = []
        var seen = Set<String>()
        for aliasDraft in aliases {
            let alias = aliasDraft.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !alias.isEmpty else { continue }
            let otherTargets = store.matchingTags(for: alias).filter {
                TagCustomizationStore.normalized($0) != TagCustomizationStore.normalized(tagName)
            }
            if !otherTargets.isEmpty {
                let targets = otherTargets.joined(separator: "、")
                let warning = String(localized: "别名“\(alias)”已匹配其他个人标签：\(targets)")
                if seen.insert(warning).inserted {
                    warnings.append(warning)
                }
            }

            if let canonical = TagTranslationService.shared.canonicalTag(matching: alias),
               TagCustomizationStore.normalized(canonical) != TagCustomizationStore.normalized(tagName) {
                let warning = String(localized: "别名“\(alias)”也是已知原始标签“\(canonical)”")
                if seen.insert(warning).inserted {
                    warnings.append(warning)
                }
            }
        }
        return warnings
    }

    var body: some View {
        Form {
            Section {
                LabeledContent(String(localized: "原始标签")) {
                    Text(tagName)
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }

                if let officialTranslation, !officialTranslation.isEmpty {
                    LabeledContent(String(localized: "官方译文")) {
                        Text(officialTranslation)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                if let bundledTranslation, !bundledTranslation.isEmpty {
                    LabeledContent(String(localized: "内置译文")) {
                        Text(bundledTranslation)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            } header: {
                Text(String(localized: "参考"))
            }

            Section {
                Picker(String(localized: "编辑语言"), selection: $selectedLanguageID) {
                    ForEach(Self.languages) { language in
                        Text(language.name).tag(language.id)
                    }
                }

                TextField(
                    String(localized: "自定义译文"),
                    text: Binding(
                        get: { translations[selectedLanguageID] ?? "" },
                        set: { translations[selectedLanguageID] = $0 }
                    ),
                    axis: .vertical
                )
                .lineLimit(1...3)

                Button(String(localized: "清除当前自定义译文"), role: .destructive) {
                    translations[selectedLanguageID] = nil
                }
            } header: {
                Text(String(localized: "自定义译文"))
            } footer: {
                if currentModeUsesCustom {
                    Text(String(localized: "当前显示模式会优先使用自定义译文，再使用本地译文。"))
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "当前显示模式未启用自定义译文。"))
                        NavigationLink {
                            TranslationSettingView()
                        } label: {
                            Text(String(localized: "前往翻译设置启用自定义译文"))
                        }
                    }
                }
            }

            Section {
                ForEach($aliases) { $alias in
                    HStack(spacing: 8) {
                        TextField(String(localized: "别名"), text: $alias.value)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                        Button {
                            aliases.removeAll { $0.id == alias.id }
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "移除别名"))
                    }
                }

                Button {
                    aliases.append(AliasDraft(value: ""))
                } label: {
                    Label(String(localized: "添加别名"), systemImage: "plus")
                }

                Button(String(localized: "清除所有别名"), role: .destructive) {
                    aliases.removeAll()
                }
            } header: {
                Text(String(localized: "别名"))
            } footer: {
                Text(String(localized: "别名不能包含空格或换行，不能是 OR，也不能以短横线开头。重复别名会自动合并。"))
            }

            if !conflictWarnings.isEmpty {
                Section {
                    ForEach(conflictWarnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text(String(localized: "搜索冲突提示"))
                } footer: {
                    Text(String(localized: "保存仍会生效；搜索时原始标签优先。"))
                }
            }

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

            if let validationMessage {
                Section {
                    Text(validationMessage)
                        .foregroundStyle(.red)
                }
            }

            if let saveError {
                Section {
                    Text(saveError)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(String(localized: "编辑标签"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(String(localized: "取消")) {
                    cancel()
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(String(localized: "保存")) {
                    save()
                }
                .disabled(!hasChanges)
            }
        }
        .interactiveDismissDisabled(hasChanges)
        .confirmationDialog(
            String(localized: "放弃未保存的修改？"),
            isPresented: $showingDiscardConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(localized: "放弃修改"), role: .destructive) {
                dismiss()
            }
            Button(String(localized: "继续编辑"), role: .cancel) { }
        }
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 560, minHeight: 480)
        #endif
    }

    private func cancel() {
        if hasChanges {
            showingDiscardConfirmation = true
        } else {
            dismiss()
        }
    }

    private func save() {
        let cleanedAliases = aliases.compactMap { alias -> String? in
            let value = alias.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }

        for alias in cleanedAliases {
            let normalized = alias.lowercased()
            if alias.contains(where: { $0.isWhitespace }) || normalized == "or" || alias.hasPrefix("-") {
                validationMessage = String(localized: "别名不能包含空格或换行，不能是 OR，也不能以短横线开头。")
                return
            }
        }

        var seenAliases = Set<String>()
        let uniqueAliases = cleanedAliases.filter { alias in
            let key = alias.lowercased()
            return seenAliases.insert(key).inserted
        }
        let cleanedTranslations = translations.reduce(into: [String: String]()) { result, item in
            let value = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                result[item.key] = value
            }
        }

        do {
            try store.save(tagName: tagName, customTranslations: cleanedTranslations, aliases: uniqueAliases)
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}

#Preview {
    NavigationStack {
        TagCustomizationEditor(tagName: "ファンタジー", officialTranslation: "奇幻")
    }
    .environment(ThemeManager.shared)
}
