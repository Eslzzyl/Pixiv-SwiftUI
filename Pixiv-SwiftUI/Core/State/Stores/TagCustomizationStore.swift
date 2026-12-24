import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class TagCustomizationStore {
    static let shared = TagCustomizationStore()

    private(set) var records: [TagCustomizationRecord] = []
    private(set) var revision: UInt = 0
    private(set) var error: AppError?
    private(set) var isLoaded = false
    private var recordsByName: [String: TagCustomizationRecord] = [:]
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private var exactIndex: [String: [String]] = [:]
    @ObservationIgnored private var indexLanguage = ""

    static var currentLanguageID: String {
        let language = Locale.current.language
        let code = language.languageCode?.identifier ?? "en"
        if code == "zh" {
            return language.script?.identifier == "Hant" ? "zh-Hant" : "zh-Hans"
        }
        return code == "ja" ? "ja" : "en"
    }

    init(modelContainer: ModelContainer = DataContainer.shared.modelContainer) {
        context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        loadRecords(notify: false)
    }

    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping.lowercased()
    }

    func reload() {
        loadRecords(notify: true)
    }

    private func loadRecords(notify: Bool) {
        do {
            let models = try context.fetch(FetchDescriptor<TagCustomization>())
            isLoaded = true
            error = nil
            publish(models.map(\.record), notify: notify)
        } catch {
            self.error = .databaseError(error.localizedDescription)
        }
    }

    func record(for tagName: String) -> TagCustomizationRecord? {
        recordsByName[tagName]
    }

    func matchingTags(for text: String) -> [String] {
        _ = revision
        if indexLanguage != Self.currentLanguageID {
            rebuildIndex()
        }
        return exactIndex[Self.normalized(text)] ?? []
    }

    func save(tagName: String, customTranslations: [String: String], aliases: [String]) throws {
        let record = try validated(TagCustomizationRecord(
            tagName: tagName,
            customTranslations: customTranslations,
            aliases: aliases,
            updatedAt: Date()
        ))
        try ensureLoaded()
        do {
            let targetName = record.tagName
            var descriptor = FetchDescriptor<TagCustomization>(predicate: #Predicate { $0.tagName == targetName })
            descriptor.fetchLimit = 1
            let existing = try context.fetch(descriptor).first
            let empty = record.customTranslations.isEmpty && record.aliases.isEmpty
            if empty {
                if let existing { context.delete(existing) }
            } else if let existing {
                existing.customTranslations = record.customTranslations
                existing.aliases = record.aliases
                existing.updatedAt = record.updatedAt
            } else {
                context.insert(TagCustomization(record: record))
            }
            try context.save()
            var updated = records.filter { $0.tagName != record.tagName }
            if !empty { updated.append(record) }
            publish(updated)
            error = nil
        } catch {
            context.rollback()
            let failure = AppError.databaseError(error.localizedDescription)
            self.error = failure
            throw failure
        }
    }

    func remove(tagNames: Set<String>) throws {
        try ensureLoaded()
        do {
            let models = try context.fetch(FetchDescriptor<TagCustomization>())
            for model in models where tagNames.contains(model.tagName) {
                context.delete(model)
            }
            try context.save()
            publish(records.filter { !tagNames.contains($0.tagName) })
            error = nil
        } catch {
            context.rollback()
            let failure = AppError.databaseError(error.localizedDescription)
            self.error = failure
            throw failure
        }
    }

    func replaceAll(_ records: [TagCustomizationRecord]) throws {
        let validatedRecords = try records.map(validated)
        let names = validatedRecords.map(\.tagName)
        guard Set(names).count == names.count else {
            throw TagCustomizationValidationError.duplicateTags
        }
        try ensureLoaded()
        do {
            let models = try context.fetch(FetchDescriptor<TagCustomization>())
            let byName = Dictionary(uniqueKeysWithValues: validatedRecords.map { ($0.tagName, $0) })
            var remaining = byName
            for model in models {
                if let record = remaining.removeValue(forKey: model.tagName),
                   !record.customTranslations.isEmpty || !record.aliases.isEmpty {
                    model.customTranslations = record.customTranslations
                    model.aliases = record.aliases
                    model.updatedAt = record.updatedAt
                } else {
                    context.delete(model)
                }
            }
            for record in remaining.values where !record.customTranslations.isEmpty || !record.aliases.isEmpty {
                context.insert(TagCustomization(record: record))
            }
            try context.save()
            publish(validatedRecords.filter { !$0.customTranslations.isEmpty || !$0.aliases.isEmpty })
            error = nil
        } catch {
            context.rollback()
            let failure = AppError.databaseError(error.localizedDescription)
            self.error = failure
            throw failure
        }
    }

    private func ensureLoaded() throws {
        if !isLoaded { reload() }
        if !isLoaded {
            throw error ?? AppError.databaseError(String(localized: "个人标签数据读取失败"))
        }
    }

    private func validated(_ record: TagCustomizationRecord) throws -> TagCustomizationRecord {
        let name = record.tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw TagCustomizationValidationError.emptyTag }
        var seen = Set<String>()
        var aliases: [String] = []
        for value in record.aliases {
            let alias = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !alias.isEmpty else { continue }
            guard !alias.contains(where: \.isWhitespace), alias.uppercased() != "OR", !alias.hasPrefix("-") else {
                throw TagCustomizationValidationError.invalidAlias
            }
            let normalized = Self.normalized(alias)
            if normalized != Self.normalized(name), seen.insert(normalized).inserted {
                aliases.append(alias)
            }
        }
        let translations = record.customTranslations.compactMapValues { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return TagCustomizationRecord(
            tagName: name,
            customTranslations: translations,
            aliases: aliases,
            updatedAt: record.updatedAt
        )
    }

    private func publish(_ records: [TagCustomizationRecord], notify: Bool = true) {
        self.records = records.sorted { $0.tagName.localizedStandardCompare($1.tagName) == .orderedAscending }
        recordsByName = Dictionary(uniqueKeysWithValues: records.map { ($0.tagName, $0) })
        rebuildIndex()
        revision &+= 1
        if notify {
            NotificationCenter.default.post(name: .tagCustomizationsDidChange, object: self)
        }
    }

    private func rebuildIndex() {
        indexLanguage = Self.currentLanguageID
        var index: [String: Set<String>] = [:]
        for record in records {
            for alias in record.aliases {
                index[Self.normalized(alias), default: []].insert(record.tagName)
            }
            if let translation = record.customTranslations[indexLanguage] {
                index[Self.normalized(translation), default: []].insert(record.tagName)
            }
        }
        exactIndex = index.mapValues { $0.sorted() }
    }
}

private enum TagCustomizationValidationError: LocalizedError {
    case emptyTag
    case invalidAlias
    case duplicateTags

    var errorDescription: String? {
        switch self {
        case .emptyTag:
            return String(localized: "请输入 Pixiv 原始标签")
        case .invalidAlias:
            return String(localized: "搜索别名需要是单个词，支持中文与英文；请移除空格、换行、开头的减号或保留词 OR。")
        case .duplicateTags:
            return String(localized: "个人标签数据中存在重复的原始标签")
        }
    }
}

extension Notification.Name {
    static let tagCustomizationsDidChange = Notification.Name("tagCustomizationsDidChange")
}
