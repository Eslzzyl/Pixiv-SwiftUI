import SwiftUI
import Kingfisher

struct GeneralSettingsView: View {
    @Environment(UserSettingStore.self) var userSettingStore
    @Environment(AccountStore.self) var accountStore
    @State private var cacheSize: String = "计算中..."
    @State private var showingClearCacheAlert = false
    @State private var isClearingCache = false
    @State private var imageCacheSettings = ImageCacheSettingsStore.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var usesRegularWidthLayout: Bool {
        #if os(macOS)
        true
        #else
        horizontalSizeClass == .regular
        #endif
    }

    private var availableMainItems: [NavigationItem] {
        usesRegularWidthLayout ? NavigationItem.mainItems : NavigationItem.mainItemsForPhone
    }

    var body: some View {
        Form {
            imageQualitySection
            layoutSection
            startupSection
            ugoiraSection
            #if os(macOS)
            macOSSection
            #endif
            privateLikeSection
            cacheSection
        }
        .formStyle(.grouped)
        .navigationTitle(String(localized: "通用"))
        .task {
            await loadCacheSize()
        }
        .alert(String(localized: "确认清除缓存"), isPresented: $showingClearCacheAlert) {
            Button(String(localized: "取消"), role: .cancel) { }
            Button(String(localized: "清除"), role: .destructive) {
                Task { await clearCache() }
            }
        } message: {
            Text(String(localized: "您确定要清除所有图片缓存吗？此操作不可撤销。"))
        }
    }

    private var imageQualitySection: some View {
        Section {
            LabeledContent(String(localized: "列表预览画质")) {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.feedPreviewQuality },
                    set: { try? userSettingStore.setFeedPreviewQuality($0) }
                )) {
                    Text(String(localized: "中等")).tag(0)
                    Text(String(localized: "大图")).tag(1)
                    Text(String(localized: "原图")).tag(2)
                }
                #if os(macOS)
                .pickerStyle(.menu)
                #else
                .pickerStyle(.segmented)
                .frame(minWidth: 180)
                #endif
            }

            LabeledContent(String(localized: "插画详情页画质")) {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.pictureQuality },
                    set: { try? userSettingStore.setPictureQuality($0) }
                )) {
                    Text(String(localized: "中等")).tag(0)
                    Text(String(localized: "大图")).tag(1)
                    Text(String(localized: "原图")).tag(2)
                }
                #if os(macOS)
                .pickerStyle(.menu)
                #else
                .pickerStyle(.segmented)
                .frame(minWidth: 180)
                #endif
            }

            LabeledContent(String(localized: "漫画详情页画质")) {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.mangaQuality },
                    set: { try? userSettingStore.setMangaQuality($0) }
                )) {
                    Text(String(localized: "中等")).tag(0)
                    Text(String(localized: "大图")).tag(1)
                    Text(String(localized: "原图")).tag(2)
                }
                #if os(macOS)
                .pickerStyle(.menu)
                #else
                .pickerStyle(.segmented)
                .frame(minWidth: 180)
                #endif
            }

            LabeledContent(String(localized: "大图预览画质")) {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.zoomQuality },
                    set: { try? userSettingStore.setZoomQuality($0) }
                )) {
                    Text(String(localized: "中等")).tag(0)
                    Text(String(localized: "大图")).tag(1)
                    Text(String(localized: "原图")).tag(2)
                }
                #if os(macOS)
                .pickerStyle(.menu)
                #else
                .pickerStyle(.segmented)
                .frame(minWidth: 180)
                #endif
            }

            LabeledContent(String(localized: "多页插画预取")) {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.listMultiPagePrefetchCount },
                    set: { try? userSettingStore.setListMultiPagePrefetchCount($0) }
                )) {
                    Text(String(localized: "不额外预取")).tag(0)
                    Text(String(localized: "前 2 页")).tag(2)
                    Text(String(localized: "前 3 页")).tag(3)
                    Text(String(localized: "前 5 页")).tag(5)
                    Text(String(localized: "前 8 页")).tag(8)
                    Text(String(localized: "前 10 页")).tag(10)
                    Text(String(localized: "全部页")).tag(-1)
                }
                .tint(.secondary)
                .pickerStyle(.menu)
            }

            Toggle(String(localized: "允许低画质过渡与回退"), isOn: Binding(
                get: { userSettingStore.userSetting.progressiveQualityFallback },
                set: { try? userSettingStore.setProgressiveQualityFallback($0) }
            ))
        } header: {
            Text(String(localized: "图片质量"))
        } footer: {
            Text(String(localized: "中等画质节省流量，大图画质更清晰，原图画质最高清（可能消耗更多流量）。开启低画质过渡与回退时，进入详情或全屏将先展示已缓存的低画质并显示进度环，目标画质就绪后自动替换；关闭后将直接等待目标画质就绪。"))
        }
    }

    private var layoutSection: some View {
        Section {
            LabeledContent(String(localized: "列数模式")) {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.gridColumnMode },
                    set: { try? userSettingStore.setGridColumnMode($0) }
                )) {
                    Text(String(localized: "自适应")).tag(0)
                    Text(String(localized: "手动指定")).tag(1)
                }
                .tint(.secondary)
                .pickerStyle(.menu)
            }

            if userSettingStore.userSetting.gridColumnMode == 1 {
                LabeledContent(String(localized: "窄内容区列数")) {
                    Picker("", selection: Binding(
                        get: { userSettingStore.userSetting.compactGridColumnCount },
                        set: { try? userSettingStore.setCompactGridColumnCount($0) }
                    )) {
                        ForEach(1...8, id: \.self) { count in
                            Text(String(localized: "\(count) 列")).tag(count)
                        }
                    }
                    .tint(.secondary)
                    .pickerStyle(.menu)
                }

                LabeledContent(String(localized: "标准内容区列数")) {
                    Picker("", selection: Binding(
                        get: { userSettingStore.userSetting.standardGridColumnCount },
                        set: { try? userSettingStore.setStandardGridColumnCount($0) }
                    )) {
                        ForEach(1...8, id: \.self) { count in
                            Text(String(localized: "\(count) 列")).tag(count)
                        }
                    }
                    .tint(.secondary)
                    .pickerStyle(.menu)
                }

                LabeledContent(String(localized: "宽内容区列数")) {
                    Picker("", selection: Binding(
                        get: { userSettingStore.userSetting.wideGridColumnCount },
                        set: { try? userSettingStore.setWideGridColumnCount($0) }
                    )) {
                        ForEach(1...8, id: \.self) { count in
                            Text(String(localized: "\(count) 列")).tag(count)
                        }
                    }
                    .tint(.secondary)
                    .pickerStyle(.menu)
                }
            }

            LabeledContent(String(localized: "多页插画浏览模式")) {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.multiPageBrowseMode },
                    set: { try? userSettingStore.setMultiPageBrowseMode($0) }
                )) {
                    Text(String(localized: "水平翻页")).tag(0)
                    Text(String(localized: "条式阅读")).tag(1)
                }
                .tint(.secondary)
                .pickerStyle(.menu)
            }

            Toggle(String(localized: "详情页标签紧凑重排"), isOn: Binding(
                get: { userSettingStore.userSetting.tagLayoutOptimizationEnabled },
                set: { try? userSettingStore.setTagLayoutOptimizationEnabled($0) }
            ))
            .toggleStyle(.switch)
        } header: {
            Text(String(localized: "布局"))
        } footer: {
            Text(String(localized: "关闭后详情页标签将严格按照 API 返回顺序排列。"))
        }
    }

    #if os(macOS)
    private var macOSSection: some View {
        Section {
            Toggle("关闭所有窗口后退出程序", isOn: Binding(
                get: { userSettingStore.userSetting.quitAfterWindowClosed },
                set: { try? userSettingStore.setQuitAfterWindowClosed($0) }
            ))
            .toggleStyle(.switch)
        } header: {
            Text("macOS 行为")
        }
    }
    #endif

    private var ugoiraSection: some View {
        Section {
            Toggle(String(localized: "自动播放动图"), isOn: Binding(
                get: { userSettingStore.userSetting.autoPlayUgoira },
                set: { try? userSettingStore.setAutoPlayUgoira($0) }
            ))

            Toggle(String(localized: "显示动图头像"), isOn: Binding(
                get: { userSettingStore.userSetting.showGifAvatar },
                set: { try? userSettingStore.setShowGifAvatar($0) }
            ))
        } header: {
            Text(String(localized: "动图"))
        } footer: {
            Text(String(localized: "开启后自动播放动图（无缓存时会自动下载）"))
        }
    }

    private var startupSection: some View {
        Section {
            LabeledContent(String(localized: "默认启动标签页")) {
                Picker("", selection: Binding(
                    get: { NavigationItem(rawValue: userSettingStore.userSetting.defaultTab) ?? .recommend },
                    set: { try? userSettingStore.setDefaultTab($0) }
                )) {
                    ForEach(availableMainItems) { item in
                        Text(item.title).tag(item)
                    }
                }
                .tint(.secondary)
                .pickerStyle(.menu)
            }

            LabeledContent(String(localized: "默认搜索排序")) {
                Picker("", selection: Binding(
                    get: { SearchSortOption(rawValue: userSettingStore.userSetting.defaultSearchSort) ?? .dateDesc },
                    set: { try? userSettingStore.setDefaultSearchSort($0) }
                )) {
                    ForEach(SearchSortOption.allCases, id: \.self) { option in
                        Text(option.displayName(isPremium: accountStore.currentAccount?.isPremium == 1)).tag(option)
                    }
                }
                .tint(.secondary)
                .pickerStyle(.menu)
            }

            Toggle(String(localized: "热门排序时显示收藏数"), isOn: Binding(
                get: { userSettingStore.userSetting.showSearchPopularBookmarkCount },
                set: { try? userSettingStore.setShowSearchPopularBookmarkCount($0) }
            ))
            .toggleStyle(.switch)
        } header: {
            Text(String(localized: "启动"))
        }
    }

    private var privateLikeSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { userSettingStore.userSetting.defaultPrivateLike },
                set: { try? userSettingStore.setDefaultPrivateLike($0) }
            )) {
                Label(String(localized: "默认私密收藏"), systemImage: "heart.slash")
            }
            .toggleStyle(.switch)
        } header: {
            Text(String(localized: "收藏设置"))
        } footer: {
            Text(String(localized: "开启后，收藏作品时将默认为非公开状态"))
        }
    }

    private var cacheSection: some View {
        Section {
            HStack {
                Text(String(localized: "图片缓存大小"))
                Spacer()
                Text(cacheSize)
                    .foregroundColor(.secondary)
            }

            LabeledContent(String(localized: "磁盘缓存上限")) {
                Picker("", selection: Binding(
                    get: { imageCacheSettings.diskLimit },
                    set: { limit in
                        Task {
                            await imageCacheSettings.updateDiskLimit(limit)
                            await loadCacheSize()
                        }
                    }
                )) {
                    ForEach(ImageCacheDiskLimit.allCases) { limit in
                        Text(limit.title).tag(limit)
                    }
                }
                .tint(.secondary)
                .pickerStyle(.menu)
                .disabled(imageCacheSettings.isApplying)
            }

            #if os(macOS)
            LabeledContent(String(localized: "清除缓存")) {
                Button(role: .destructive) {
                    showingClearCacheAlert = true
                } label: {
                    HStack {
                        if isClearingCache {
                            ProgressView()
                                #if os(macOS)
                                .controlSize(.small)
                                #endif
                        } else {
                            Text(String(localized: "清除"))
                        }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isClearingCache)
            }
            #else
            Button(role: .destructive) {
                showingClearCacheAlert = true
            } label: {
                ZStack {
                    if isClearingCache {
                        ProgressView()
                            .tint(.red)
                    } else {
                        Text(String(localized: "清除所有图片缓存"))
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 44)
            }
            .disabled(isClearingCache)
            #endif
        } header: {
            Text(String(localized: "缓存管理"))
        } footer: {
            Text(String(localized: "清除缓存后将重新下载图片，可能会消耗更多流量。"))
        }
    }

    private func loadCacheSize() async {
        do {
            async let imageCacheSize = Kingfisher.ImageCache.default.diskStorageSize
            async let ugoiraCacheSize = UgoiraFrameArchive.diskStorageSize(
                at: UgoiraResourceLoader.cacheRoot
            )
            let (images, frames) = try await (imageCacheSize, ugoiraCacheSize)
            cacheSize = formatSize(Int64(images) + frames)
        } catch {
            cacheSize = "获取失败"
        }
    }

    private func clearCache() async {
        guard !isClearingCache else { return }
        isClearingCache = true
        defer { isClearingCache = false }

        Kingfisher.ImageCache.default.clearMemoryCache()
        await Kingfisher.ImageCache.default.clearDiskCache()
        do {
            try await UgoiraResourceLoader.shared.clearCache()
            await loadCacheSize()
        } catch {
            AppLog.cache.error("清理动图缓存失败: \(error)")
            cacheSize = error.localizedDescription
        }
    }

    private func formatSize(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1024 / 1024
        if mb > 1024 {
            return String(format: "%.2f GB", mb / 1024)
        } else {
            return String(format: "%.2f MB", mb)
        }
    }
}

#Preview {
    NavigationStack {
        GeneralSettingsView()
    }
}
