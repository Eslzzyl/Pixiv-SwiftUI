import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class FavoriteTagsStore {
    static let shared = FavoriteTagsStore(observesAccountChanges: true)

    private(set) var favorites: [FavoriteTagRecord] = []
    private(set) var updates: [FavoriteTagUpdate] = []
    private(set) var revision: UInt = 0
    var error: AppError?
    private(set) var isChecking = false
    private(set) var activeAccountID: String?
    private(set) var isLoaded = false

    @ObservationIgnored private let api: FavoriteTagsAPI
    @ObservationIgnored private let authSession: AuthSessionProtocol
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let requestBudget: Int
    @ObservationIgnored private let automaticCheckInterval: TimeInterval
    @ObservationIgnored private let recentCheckInterval: TimeInterval
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var checkSessionID = UUID()
    @ObservationIgnored private var activeAccountGeneration: UInt = 0
    @ObservationIgnored private var checkingTags = Set<String>()
    @ObservationIgnored private var accountObserver: FavoriteTagsAccountObserver?
    @ObservationIgnored private var checkModels: [String: FavoriteTagCheckPersist] = [:]
    @ObservationIgnored private var cacheModels: [Int: FavoriteTagIllustPersist] = [:]

    init(
        api: FavoriteTagsAPI = PixivFavoriteTagsAPI(),
        authSession: AuthSessionProtocol = AccountStore.shared,
        context: ModelContext? = nil,
        now: @escaping () -> Date = Date.init,
        requestBudget: Int = 6,
        automaticCheckInterval: TimeInterval = 300,
        recentCheckInterval: TimeInterval = 172_800,
        observesAccountChanges: Bool = false
    ) {
        self.api = api
        self.authSession = authSession
        let context = context ?? DataContainer.shared.createBackgroundContext()
        context.autosaveEnabled = false
        self.context = context
        self.now = now
        self.requestBudget = max(1, requestBudget)
        self.automaticCheckInterval = max(0, automaticCheckInterval)
        self.recentCheckInterval = max(86_400, recentCheckInterval)
        loadFavorites()
        if observesAccountChanges {
            let observer = NotificationCenter.default.addObserver(
                forName: .accountDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let accountID = AccountStore.shared.isLoggedIn ? AccountStore.shared.currentUserId : nil
                    self.activate(accountID: accountID)
                }
            }
            accountObserver = FavoriteTagsAccountObserver(observer)
        }
    }

    func isFavorite(_ tagName: String) -> Bool {
        favorites.contains { $0.tagName == tagName }
    }

    func add(tagName: String) throws {
        try ensureLoaded()
        let normalized = try normalizeTagName(tagName)
        guard !isFavorite(normalized) else { return }
        context.insert(FavoriteTagPersist(record: FavoriteTagRecord(tagName: normalized, createdAt: now())))
        try commitAndReload()
    }

    func remove(tagName: String) throws {
        try ensureLoaded()
        guard favorites.contains(where: { $0.tagName == tagName }) else { return }
        cancelChecks()
        do {
            let favoriteModels = try context.fetch(FetchDescriptor<FavoriteTagPersist>())
            for model in favoriteModels where model.tagName == tagName {
                context.delete(model)
            }
            let checks = try context.fetch(FetchDescriptor<FavoriteTagCheckPersist>())
            for check in checks where check.tagName == tagName {
                context.delete(check)
            }
            let caches = try context.fetch(FetchDescriptor<FavoriteTagIllustPersist>())
            for cache in caches where cache.tagNames.contains(tagName) {
                cache.tagNames.removeAll { $0 == tagName }
            }
            try commitAndReload()
        } catch let appError as AppError {
            throw appError
        } catch {
            rollbackAndReload()
            throw AppError.databaseError(error.localizedDescription)
        }
    }

    func replaceAll(_ newFavorites: [FavoriteTagRecord]) throws {
        try ensureLoaded()
        var normalized: [FavoriteTagRecord] = []
        var names = Set<String>()
        for record in newFavorites {
            let name = try normalizeTagName(record.tagName)
            guard names.insert(name).inserted else { continue }
            normalized.append(FavoriteTagRecord(tagName: name, createdAt: record.createdAt))
        }
        cancelChecks()
        do {
            let existing = try context.fetch(FetchDescriptor<FavoriteTagPersist>())
            let newNames = Set(normalized.map(\.tagName))
            for model in existing where !newNames.contains(model.tagName) {
                context.delete(model)
            }
            let oldNames = Set(existing.map(\.tagName))
            for record in normalized where !oldNames.contains(record.tagName) {
                context.insert(FavoriteTagPersist(record: record))
            }
            let checks = try context.fetch(FetchDescriptor<FavoriteTagCheckPersist>())
            for check in checks where !newNames.contains(check.tagName) {
                context.delete(check)
            }
            let caches = try context.fetch(FetchDescriptor<FavoriteTagIllustPersist>())
            for cache in caches {
                let retained = Set(cache.tagNames).intersection(newNames)
                cache.tagNames = normalized.compactMap { retained.contains($0.tagName) ? $0.tagName : nil }
            }
            try commitAndReload()
        } catch let appError as AppError {
            throw appError
        } catch {
            rollbackAndReload()
            throw AppError.databaseError(error.localizedDescription)
        }
    }

    func activate(accountID: String?) {
        let generation = authSession.accountGeneration
        guard activeAccountID != accountID || activeAccountGeneration != generation else { return }
        cancelChecks()
        activeAccountID = accountID
        activeAccountGeneration = generation
        error = nil
        loadAccountState()
    }

    func checkAll(force: Bool = false) async {
        if let existing = checkTask {
            await existing.value
            return
        }
        guard let accountID = activeAccountID, isLoaded, !favorites.isEmpty else { return }
        let generation = activeAccountGeneration
        let sessionID = UUID()
        checkSessionID = sessionID
        isChecking = true
        error = nil
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runChecks(accountID: accountID, generation: generation, sessionID: sessionID, force: force)
        }
        checkTask = task
        await task.value
        if checkSessionID == sessionID {
            checkTask = nil
            isChecking = false
            checkingTags.removeAll()
            revision &+= 1
        }
    }

    func cancelChecks() {
        checkSessionID = UUID()
        checkTask?.cancel()
        checkTask = nil
        isChecking = false
        checkingTags.removeAll()
        context.rollback()
        loadAccountState()
    }

    func status(for tagName: String) -> FavoriteTagCheckStatus {
        let check = checkModels[tagName]
        return FavoriteTagCheckStatus(
            lastCheckedAt: check?.lastCheckedAt,
            isChecking: checkingTags.contains(tagName),
            hasMore: check?.hasMore ?? false,
            errorMessage: check?.errorMessage,
            isInitialized: check?.isInitialized ?? false
        )
    }

    func markRead(illustIDs: Set<Int>, accountID: String) throws {
        try ensureLoaded()
        guard activeAccountID == accountID else { return }
        for id in illustIDs {
            guard let cache = cacheModels[id], !cache.isTombstone else { continue }
            cache.isRead = true
            if let index = updates.firstIndex(where: { $0.id == id }) {
                updates[index].isRead = true
            }
        }
        do {
            try context.save()
            revision &+= 1
        } catch {
            rollbackAndReload()
            throw AppError.databaseError(error.localizedDescription)
        }
    }

    private func runChecks(accountID: String, generation: UInt, sessionID: UUID, force: Bool) async {
        let order = scheduledTags()
        var remaining = requestBudget
        for tagName in order where remaining > 0 {
            guard isValid(accountID: accountID, generation: generation, sessionID: sessionID) else { return }
            guard force || !shouldThrottle(tagName: tagName) else { continue }
            checkingTags.insert(tagName)
            await checkTag(tagName, accountID: accountID, generation: generation, sessionID: sessionID)
            checkingTags.remove(tagName)
            remaining -= 1
        }
    }

    private func scheduledTags() -> [String] {
        let favoriteOrder = Dictionary(uniqueKeysWithValues: favorites.enumerated().map { ($0.element.tagName, $0.offset) })
        return favorites.map(\.tagName).sorted { lhs, rhs in
            let left = checkModels[lhs]
            let right = checkModels[rhs]
            let leftAttempt = left?.lastAttemptAt ?? .distantPast
            let rightAttempt = right?.lastAttemptAt ?? .distantPast
            if leftAttempt != rightAttempt { return leftAttempt < rightAttempt }
            if (left?.hasMore ?? false) != (right?.hasMore ?? false) {
                return left?.hasMore ?? false
            }
            if (left?.isInitialized ?? false) != (right?.isInitialized ?? false) {
                return !(left?.isInitialized ?? false)
            }
            return (favoriteOrder[lhs] ?? 0) < (favoriteOrder[rhs] ?? 0)
        }
    }

    private func checkTag(_ tagName: String, accountID: String, generation: UInt, sessionID: UUID) async {
        guard let check = checkModels[tagName] else {
            let newCheck = FavoriteTagCheckPersist(accountID: accountID, tagName: tagName)
            context.insert(newCheck)
            checkModels[tagName] = newCheck
            do {
                try context.save()
            } catch {
                rollbackAndReload()
                self.error = AppError.databaseError(error.localizedDescription)
                return
            }
            return await checkTag(tagName, accountID: accountID, generation: generation, sessionID: sessionID)
        }
        let continuation = check.hasMore && check.nextURL != nil
        let baselineAt = check.baselineAt
        let startDate: Date?
        let endDate: Date?
        let requestBaseline: Date
        if continuation {
            startDate = check.coverageStartDate
            endDate = check.coverageEndDate
            requestBaseline = baselineAt ?? now()
        } else if check.isInitialized, let completedThrough = check.completedThrough {
            startDate = completedThrough.addingTimeInterval(-recentCheckInterval)
            endDate = now()
            requestBaseline = baselineAt ?? completedThrough
            check.coverageStartDate = startDate
            check.coverageEndDate = endDate
        } else {
            startDate = nil
            endDate = nil
            requestBaseline = now()
        }
        check.lastAttemptAt = now()
        var attemptSaved = false
        var didApply = false
        do {
            try context.save()
            attemptSaved = true
            try Task.checkCancellation()
            let page: FavoriteTagSearchPage
            if continuation, let nextURL = check.nextURL {
                page = try await api.fetchNext(nextURL)
            } else {
                page = try await api.searchTag(tagName, startDate: startDate, endDate: endDate)
            }
            guard isValid(accountID: accountID, generation: generation, sessionID: sessionID), isFavorite(tagName) else { return }
            try Task.checkCancellation()
            didApply = true
            try apply(page: page, tagName: tagName, accountID: accountID, baselineAt: requestBaseline, initial: !check.isInitialized)
            if !check.isInitialized {
                check.isInitialized = true
                check.errorMessage = nil
                check.baselineAt = requestBaseline
                check.completedThrough = requestBaseline
                check.lastCheckedAt = now()
                check.hasMore = false
                check.nextURL = nil
                check.coverageStartDate = nil
                check.coverageEndDate = nil
            } else {
                check.hasMore = page.nextURL != nil
                check.nextURL = page.nextURL
                check.errorMessage = nil
                if check.hasMore {
                    check.coverageStartDate = startDate
                    check.coverageEndDate = endDate
                } else {
                    check.completedThrough = endDate ?? check.completedThrough ?? now()
                    check.lastCheckedAt = now()
                    check.coverageStartDate = nil
                    check.coverageEndDate = nil
                }
            }
            try context.save()
            loadAccountState()
            revision &+= 1
        } catch is CancellationError {
            return
        } catch {
            guard isValid(accountID: accountID, generation: generation, sessionID: sessionID) else { return }
            let message = error.localizedDescription
            if didApply || !attemptSaved {
                context.rollback()
            }
            loadAccountState()
            guard let refreshed = checkModels[tagName] else {
                self.error = AppError.databaseError(message)
                return
            }
            refreshed.errorMessage = message
            do {
                try context.save()
                self.error = didApply ? AppError.databaseError(message) : AppError.networkError(message)
            } catch {
                rollbackAndReload()
                self.error = AppError.databaseError(error.localizedDescription)
            }
        }
    }

    private func apply(page: FavoriteTagSearchPage, tagName: String, accountID: String, baselineAt: Date, initial: Bool) throws {
        let encoder = JSONEncoder()
        var seen = Set<Int>()
        for illust in page.illusts where seen.insert(illust.id).inserted {
            let data = try encoder.encode(IllustDTO.fromDomain(illust))
            if !illust.visible {
                let cache = cacheModels[illust.id] ?? FavoriteTagIllustPersist(
                    accountID: accountID, illustID: illust.id, illustData: data, tagNames: [], isRead: false,
                    isHistorical: true, displayOrder: 0, firstSeenAt: now(), updatedAt: now()
                )
                if cacheModels[illust.id] == nil { context.insert(cache); cacheModels[illust.id] = cache }
                cache.isTombstone = true
                cache.tagNames = []
                continue
            }
            guard illust.tags.contains(where: { $0.name == tagName }) else { continue }
            if let existing = cacheModels[illust.id], existing.isTombstone {
                existing.isTombstone = false
            }
            let historical: Bool
            if initial {
                historical = true
            } else if let date = parseCreateDate(illust.createDate) {
                historical = date <= baselineAt
            } else {
                historical = false
            }
            let cache: FavoriteTagIllustPersist
            if let existing = cacheModels[illust.id] {
                let hadAssociation = !existing.tagNames.isEmpty
                cache = existing
                cache.illustData = data
                cache.tagNames = orderedTags(Set(cache.tagNames).union([tagName]))
                cache.isHistorical = hadAssociation ? cache.isHistorical && historical : historical
                cache.updatedAt = now()
            } else {
                cache = FavoriteTagIllustPersist(
                    accountID: accountID, illustID: illust.id, illustData: data, tagNames: [tagName], isRead: false,
                    isHistorical: historical, displayOrder: 0, firstSeenAt: now(), updatedAt: now()
                )
                context.insert(cache)
                cacheModels[illust.id] = cache
            }
        }
    }

    private func shouldThrottle(tagName: String) -> Bool {
        guard let check = checkModels[tagName], !check.hasMore, let lastCheckedAt = check.lastCheckedAt else { return false }
        return now().timeIntervalSince(lastCheckedAt) < automaticCheckInterval
    }

    private func isValid(accountID: String, generation: UInt, sessionID: UUID) -> Bool {
        !Task.isCancelled && checkSessionID == sessionID && activeAccountID == accountID &&
            activeAccountGeneration == generation && authSession.accountGeneration == generation && authSession.currentUserId == accountID
    }

    private func loadFavorites() {
        do {
            favorites = try context.fetch(FetchDescriptor<FavoriteTagPersist>()).sorted { $0.createdAt < $1.createdAt }.map(\.record)
            isLoaded = true
            loadAccountState()
        } catch {
            isLoaded = false
            self.error = AppError.databaseError(error.localizedDescription)
        }
    }

    private func loadAccountState() {
        guard isLoaded else { return }
        updates.removeAll()
        checkModels.removeAll()
        cacheModels.removeAll()
        guard let accountID = activeAccountID else { revision &+= 1; return }
        do {
            let checks = try context.fetch(FetchDescriptor<FavoriteTagCheckPersist>(predicate: #Predicate { $0.accountID == accountID }))
            checkModels = Dictionary(uniqueKeysWithValues: checks.map { ($0.tagName, $0) })
            let caches = try context.fetch(FetchDescriptor<FavoriteTagIllustPersist>(predicate: #Predicate { $0.accountID == accountID }))
            cacheModels = Dictionary(uniqueKeysWithValues: caches.map { ($0.illustID, $0) })
            for cache in caches where !cache.isTombstone && !cache.tagNames.isEmpty {
                let dto = try JSONDecoder().decode(IllustDTO.self, from: cache.illustData)
                updates.append(FavoriteTagUpdate(illust: dto.toDomain(), tagNames: orderedTags(Set(cache.tagNames)), isRead: cache.isRead, isHistorical: cache.isHistorical))
            }
            updates.sort { lhs, rhs in
                if lhs.illust.createDate != rhs.illust.createDate { return lhs.illust.createDate > rhs.illust.createDate }
                return lhs.id > rhs.id
            }
            revision &+= 1
        } catch {
            isLoaded = false
            self.error = AppError.databaseError(error.localizedDescription)
        }
    }

    private func commitAndReload() throws {
        do {
            try context.save()
            loadFavorites()
            try ensureLoaded()
        } catch {
            rollbackAndReload()
            throw AppError.databaseError(error.localizedDescription)
        }
    }

    private func rollbackAndReload() {
        context.rollback()
        loadFavorites()
    }

    private func ensureLoaded() throws {
        guard isLoaded else { throw error ?? AppError.databaseError(String(localized: "收藏标签数据不可用")) }
    }

    private func orderedTags(_ names: Set<String>) -> [String] {
        favorites.compactMap { names.contains($0.tagName) ? $0.tagName : nil }
    }

    private func parseCreateDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        let fallback = DateFormatter()
        fallback.locale = Locale(identifier: "en_US_POSIX")
        fallback.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return fallback.date(from: value)
    }

    private func normalizeTagName(_ name: String) throws -> String {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { throw AppError.databaseError(String(localized: "收藏标签不能为空")) }
        return normalized
    }
}

private nonisolated final class FavoriteTagsAccountObserver: @unchecked Sendable {
    private let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}
