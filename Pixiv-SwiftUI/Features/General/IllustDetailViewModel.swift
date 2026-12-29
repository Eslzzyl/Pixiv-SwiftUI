import Foundation
import Kingfisher
import UniformTypeIdentifiers
import os.log

@MainActor
@Observable
final class IllustDetailViewModel {
    let illust: Illusts

    var isFollowed: Bool
    var isBookmarked: Bool
    var totalComments: Int?
    var isBlockTriggered = false
    var showDeleteConfirmation = false
    var isDeleting = false
    var isSaving = false
    var ugoiraStore: UgoiraStore?
    var detailFetched = false
    private(set) var loadedDetailAccountID: String?

    let relatedStore: RelatedIllustStore

    var authorLatestIllusts: [Illusts] = []
    var isLoadingAuthorLatestIllusts = false

    @ObservationIgnored private let accountStore: AccountStore
    @ObservationIgnored private let userSettingStore: UserSettingStore
    @ObservationIgnored private let cache: CacheStorageProtocol
    @ObservationIgnored private let api: PixivAPI
    @ObservationIgnored private var requestGeneration: UInt = 0
    @ObservationIgnored private let pagePreloader = DetailPagePreloader()
    @ObservationIgnored private var preloadPage = 0
    @ObservationIgnored private var authorLatestIllustsFetched = false

    /// Toast closure — set by the View after environment injection.
    @ObservationIgnored var showToast: ((String) -> Void)?

    init(
        illust: Illusts,
        hasLoadedDetail: Bool = false,
        accountStore: AccountStore = .shared,
        userSettingStore: UserSettingStore = .shared,
        cache: CacheStorageProtocol = CacheManager.shared,
        api: PixivAPI = .shared
    ) {
        self.illust = illust
        self.accountStore = accountStore
        self.userSettingStore = userSettingStore
        self.cache = cache
        self.api = api
        self.relatedStore = RelatedIllustStore(illustId: illust.id, accountStore: accountStore, settingStore: userSettingStore, api: api)
        self.isFollowed = illust.user.isFollowed ?? false
        self.isBookmarked = illust.isBookmarked
        self.totalComments = illust.totalComments
        detailFetched = hasLoadedDetail
        if hasLoadedDetail && illust.visible && !illust.isMuted && accountStore.isLoggedIn {
            loadedDetailAccountID = accountStore.currentUserId
        }
        NotificationCenter.default.addObserver(
            forName: .accountDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resetForAccountChange()
            }
        }
    }

    // MARK: - Computed Properties

    var isMultiPage: Bool {
        illust.pageCount > 1 || !illust.metaPages.isEmpty
    }

    var isUgoira: Bool {
        illust.type == "ugoira"
    }

    var isManga: Bool {
        illust.type == "manga"
    }

    var isLoggedIn: Bool {
        accountStore.isLoggedIn
    }

    var isOwnIllust: Bool {
        illust.user.id.stringValue == accountStore.currentUserId
    }

    // MARK: - Detail Fetching

    func fetchDetailIfNeeded() {
        guard !detailFetched else {
            if loadedDetailAccountID != nil { preloadDetailPages(around: preloadPage) }
            return
        }
        detailFetched = true
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = accountStore.accountGeneration

        let cacheKey = CacheManager.illustDetailKey(illustId: illust.id)
        if let cached: Illusts = cache.get(forKey: cacheKey), let comments = cached.totalComments, comments > 0 {
            totalComments = comments
        }

        Task {
            do {
                let detail = try await api.illustAPI.getIllustDetail(illustId: illust.id)
                await MainActor.run {
                    guard self.isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration) else { return }
                    if let comments = detail.totalComments {
                        self.totalComments = comments
                    }
                    self.isBookmarked = detail.isBookmarked
                    self.illust.isBookmarked = detail.isBookmarked
                    self.illust.bookmarkRestrict = detail.bookmarkRestrict
                    self.isFollowed = detail.user.isFollowed ?? false
                    self.illust.user.isFollowed = detail.user.isFollowed
                    illust.metaPages = detail.metaPages
                    illust.metaSinglePage = detail.metaSinglePage
                    illust.caption = detail.caption
                    if detail.visible && !detail.isMuted && self.accountStore.isLoggedIn {
                        self.loadedDetailAccountID = self.accountStore.currentUserId
                    }
                    self.preloadDetailPages(around: self.preloadPage)
                }
            } catch {
                AppLog.illust.debug("[fetchDetail] FAILED: \(error)")
            }
        }
    }

    func fetchAuthorLatestIllustsIfNeeded() {
        guard isLoggedIn,
              !isLoadingAuthorLatestIllusts,
              authorLatestIllusts.isEmpty,
              !authorLatestIllustsFetched else { return }

        authorLatestIllustsFetched = true
        isLoadingAuthorLatestIllusts = true
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = accountStore.accountGeneration
        let authorId = illust.user.id.stringValue

        Task {
            defer { isLoadingAuthorLatestIllusts = false }

            do {
                let (fetchedIllusts, _) = try await api.userAPI.getUserIllusts(
                    userId: authorId,
                    type: "illust",
                    limit: 5
                )

                guard isCurrentRequest(
                    generation: requestGeneration,
                    accountGeneration: requestAccountGeneration
                ) else { return }

                authorLatestIllusts = fetchedIllusts
                    .filter { $0.id != illust.id }
                    .prefix(4)
                    .map { $0 }
            } catch {
                AppLog.illust.debug("[fetchAuthorLatestIllusts] FAILED: \(error)")
            }
        }
    }

    // MARK: - Bookmark

    func bookmarkIllust(isPrivate: Bool = false, forceUnbookmark: Bool = false) {
        guard isLoggedIn else {
            showToast?(String(localized: "请先登录"))
            return
        }

        let wasBookmarked = isBookmarked
        let illustId = illust.id
        let requestGeneration = self.requestGeneration
        let requestAccountGeneration = accountStore.accountGeneration
        let ownerId = accountStore.currentUserId

        if forceUnbookmark && wasBookmarked {
            isBookmarked = false
            illust.isBookmarked = false
            illust.totalBookmarks -= 1
            illust.bookmarkRestrict = nil
        } else if wasBookmarked {
            illust.bookmarkRestrict = isPrivate ? "private" : "public"
        } else {
            isBookmarked = true
            illust.isBookmarked = true
            illust.totalBookmarks += 1
            illust.bookmarkRestrict = isPrivate ? "private" : "public"
        }

        Task {
            do {
                if forceUnbookmark && wasBookmarked {
                    try await api.bookmarkAPI.deleteBookmark(illustId: illustId)
                    await syncBookmarkCacheRemoval(illustId: illustId, ownerId: ownerId)
                } else if wasBookmarked {
                    try await api.bookmarkAPI.deleteBookmark(illustId: illustId)
                    try await api.bookmarkAPI.addBookmark(illustId: illustId, isPrivate: isPrivate)
                    await syncBookmarkCacheUpdate(restrict: isPrivate ? "private" : "public", ownerId: ownerId)
                } else {
                    try await api.bookmarkAPI.addBookmark(illustId: illustId, isPrivate: isPrivate)
                    await syncBookmarkCacheAdd(restrict: isPrivate ? "private" : "public", ownerId: ownerId)
                }
            } catch {
                await MainActor.run {
                    guard self.isCurrentRequest(generation: requestGeneration, accountGeneration: requestAccountGeneration) else { return }
                    if forceUnbookmark && wasBookmarked {
                        isBookmarked = true
                        illust.isBookmarked = true
                        illust.totalBookmarks += 1
                        illust.bookmarkRestrict = isPrivate ? "private" : "public"
                    } else if wasBookmarked {
                        illust.bookmarkRestrict = isPrivate ? "public" : "private"
                    } else {
                        isBookmarked = false
                        illust.isBookmarked = false
                        illust.totalBookmarks -= 1
                        illust.bookmarkRestrict = nil
                    }
                }
            }
        }
    }

    // MARK: - Delete

    func deleteIllust() async {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }

        do {
            let type = isManga ? "manga" : "illust"
            try await api.illustAPI.deleteIllust(illustId: illust.id, type: type)
            await MainActor.run {
                self.showToast?(String(localized: "作品已删除"))
            }
        } catch {
            await MainActor.run {
                self.showToast?(String(localized: "删除失败"))
            }
        }
    }

    func preloadDetailPages(around page: Int, radius: Int = 2) {
        preloadPage = page
        guard radius > 0, illust.metaPages.indices.contains(page) else {
            pagePreloader.cancelAll()
            return
        }
        let settings = userSettingStore.userSetting
        let quality = isManga ? settings.mangaQuality : settings.pictureQuality
        func pageURL(_ index: Int) -> URL? {
            guard let value = ImageURLHelper.getPageImageURL(from: illust, page: index, quality: quality),
                  !value.isEmpty else { return nil }
            return URL(string: value)
        }

        var neighbors: [URL] = []
        for distance in 1...radius {
            for index in [page + distance, page - distance] where illust.metaPages.indices.contains(index) {
                if let url = pageURL(index), !neighbors.contains(url) {
                    neighbors.append(url)
                }
            }
        }
        pagePreloader.update(current: pageURL(page), neighbors: neighbors)
    }

    // MARK: - Save (iOS)

    func saveIllust() async {
        await enqueueSave()
    }

    // MARK: - Save (macOS)

    func performSave(to url: URL) async {
        await enqueueSave(customSaveURL: url)
    }

    private func enqueueSave(customSaveURL: URL? = nil) async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }

        let result: DownloadStore.EnqueueResult
        if isUgoira {
            AppLog.illust.debug("开始保存动图: \(self.illust.id)")
            result = await DownloadStore.shared.addUgoiraTask(illust, customSaveURL: customSaveURL)
        } else {
            let quality = userSettingStore.userSetting.downloadQuality
            result = await DownloadStore.shared.addTask(illust, quality: quality, customSaveURL: customSaveURL)
        }

        let message: String
        switch result {
        case .added: message = String(localized: "已添加到下载队列")
        case .waiting: message = String(localized: "等待中")
        case .downloading: message = String(localized: "正在下载")
        case .paused: message = String(localized: "已暂停")
        }
        showToast?(message)
    }

    func isMultiPageSave() -> Bool {
        !isUgoira && illust.pageCount > 1
    }

    func saveFilename(quality: Int) -> String {
        let safeTitle = ImageSaver.sanitizeFilename(illust.title)
        let safeAuthor = ImageSaver.sanitizeFilename(illust.user.name)
        let firstUrl = ImageURLHelper.getImageURL(from: illust, quality: quality)
        let ext = (firstUrl as NSString).pathExtension.lowercased()

        if ext == "png" {
            return "\(safeAuthor)_\(safeTitle).png"
        } else {
            return "\(safeAuthor)_\(safeTitle).jpg"
        }
    }

    func saveAllowedTypes(quality: Int) -> [UTType] {
        let firstUrl = ImageURLHelper.getImageURL(from: illust, quality: quality)
        let ext = (firstUrl as NSString).pathExtension.lowercased()
        return ext == "png" ? [.png, .jpeg] : [.jpeg, .png]
    }

    // MARK: - Bookmark Cache Sync

    private func syncBookmarkCacheUpdate(restrict: String, ownerId: String) async {
        guard userSettingStore.userSetting.bookmarkCacheEnabled else { return }
        await MainActor.run {
            BookmarkCacheStore.shared.addOrUpdateCache(
                illust: illust,
                ownerId: ownerId,
                bookmarkRestrict: restrict
            )
        }
    }

    private func syncBookmarkCacheRemoval(illustId: Int, ownerId: String) async {
        guard userSettingStore.userSetting.bookmarkCacheEnabled else { return }
        await MainActor.run {
            BookmarkCacheStore.shared.removeCache(
                illustId: illustId,
                ownerId: ownerId
            )
        }
    }

    private func syncBookmarkCacheAdd(restrict: String, ownerId: String) async {
        guard userSettingStore.userSetting.bookmarkCacheEnabled else { return }
        await MainActor.run {
            BookmarkCacheStore.shared.addOrUpdateCache(
                illust: illust,
                ownerId: ownerId,
                bookmarkRestrict: restrict
            )
        }

        if userSettingStore.userSetting.bookmarkAutoPreload {
            let settings = userSettingStore.userSetting
            let quality = BookmarkCacheQuality(rawValue: settings.bookmarkCacheQuality) ?? .large
            let allPages = settings.bookmarkCacheAllPages
            let urls = illust.getImageURLs(quality: quality, allPages: allPages)
            try? await BookmarkCacheService.shared.preloadImages(urls: urls)
            await MainActor.run {
                BookmarkCacheStore.shared.updatePreloadStatus(
                    illustId: illust.id,
                    ownerId: ownerId,
                    preloaded: true,
                    quality: quality,
                    allPages: allPages
                )
            }
        }
    }

    private func resetForAccountChange() {
        requestGeneration &+= 1
        pagePreloader.cancelAll()
        detailFetched = false
        loadedDetailAccountID = nil
        relatedStore.reset()
        authorLatestIllusts = []
        isLoadingAuthorLatestIllusts = false
        authorLatestIllustsFetched = false
        isBookmarked = false
        isFollowed = false
        if accountStore.isLoggedIn {
            fetchDetailIfNeeded()
        }
    }

    private func isCurrentRequest(generation: UInt, accountGeneration: UInt) -> Bool {
        self.requestGeneration == generation && accountStore.accountGeneration == accountGeneration
    }
}

@MainActor
private final class DetailPagePreloader {
    private var active: [URL: Task<Void, Never>] = [:]
    private var pending: [URL] = []

    deinit {
        for task in active.values { task.cancel() }
    }

    func cancelAll() {
        update(current: nil, neighbors: [])
    }

    func update(current: URL?, neighbors: [URL]) {
        var cancelled = 0
        for url in active.keys where url != current && !neighbors.contains(url) {
            active.removeValue(forKey: url)?.cancel()
            cancelled += 1
        }
        pending = neighbors.filter { $0 != current && active[$0] == nil }
        let reused = active.count
        let queued = pending.count
        if reused + cancelled + queued > 0 {
            AppLog.network.debug("detail prefetch updated reused=\(reused) cancelled=\(cancelled) queued=\(queued)")
        }
        startPending()
    }

    private func startPending() {
        while active.count < 2, !pending.isEmpty {
            let url = pending.removeFirst()
            active[url] = Task { [weak self] in
                await Self.preload(url)
                guard !Task.isCancelled, let self else { return }
                self.active.removeValue(forKey: url)
                self.startPending()
            }
        }
    }

    private static func preload(_ url: URL) async {
        guard !Task.isCancelled else { return }
        let cache = ImageCache.default
        let key = url.cacheKey
        let type = await cache.imageCachedTypeAsync(forKey: key)
        guard !Task.isCancelled else { return }
        let imageKey = PixivImageRequestLogContext.key(for: url)
        guard type == .none else {
            AppLog.network.debug("detail prefetch hit cache=\(String(describing: type), privacy: .public) imageKey=\(imageKey, privacy: .public)")
            return
        }
        let provider = DirectImageDataProvider(
            url: url,
            cacheKey: key,
            priority: ImageRequestPriority.prefetch,
            usesSegmentedDownload: PixivNetworkConfiguration.isOriginalImageURL(url)
        )
        do {
            let data = try await provider.data()
            try Task.checkCancellation()
            try await cache.storeToDisk(data, forKey: key, processorIdentifier: DefaultImageProcessor.default.identifier)
            AppLog.network.debug("detail prefetch stored imageKey=\(imageKey, privacy: .public) bytes=\(data.count)")
        } catch {
            guard !Task.isCancelled else { return }
            AppLog.network.debug("detail prefetch failed imageKey=\(imageKey, privacy: .public) error=\(error.localizedDescription)")
        }
    }
}
