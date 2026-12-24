import SwiftUI

struct ProfileSettingView: View {
    @Environment(\ .dismiss) private var dismiss
    @Environment(UserSettingStore.self) var userSettingStore
    @Environment(AccountStore.self) var accountStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Binding var isPresented: Bool
    @State private var showingResetAlert = false

    init(isPresented: Binding<Bool> = .constant(false)) {
        self._isPresented = isPresented
    }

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
            generalSection
            #if os(iOS)
            appearanceSection
            filterSection
            featureSection
            resetSection
            #endif
            aboutSection
        }
        .formStyle(.grouped)
        .navigationTitle("设置")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isPresented = false
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .medium))
                }
                .buttonStyle(.plain)
            }
            #endif
        }
        .alert("确认重置", isPresented: $showingResetAlert) {
            Button("取消", role: .cancel) { }
            Button("重置", role: .destructive) {
            }
        } message: {
            Text("确定要重置所有设置为默认值吗？")
        }
    }

    private var generalSection: some View {
        Section {
            LabeledContent("列表预览画质") {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.feedPreviewQuality },
                    set: { try? userSettingStore.setFeedPreviewQuality($0) }
                )) {
                    Text("中等").tag(0)
                    Text("大图").tag(1)
                    Text("原图").tag(2)
                }
                #if os(macOS)
                .pickerStyle(.menu)
                .frame(width: 100)
                #else
                .pickerStyle(.segmented)
                .frame(width: 150)
                #endif
            }

            LabeledContent("插画详情页画质") {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.pictureQuality },
                    set: { try? userSettingStore.setPictureQuality($0) }
                )) {
                    Text("中等").tag(0)
                    Text("大图").tag(1)
                    Text("原图").tag(2)
                }
                #if os(macOS)
                .pickerStyle(.menu)
                .frame(width: 100)
                #else
                .pickerStyle(.segmented)
                .frame(width: 150)
                #endif
            }

            LabeledContent("漫画详情页画质") {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.mangaQuality },
                    set: { try? userSettingStore.setMangaQuality($0) }
                )) {
                    Text("中等").tag(0)
                    Text("大图").tag(1)
                    Text("原图").tag(2)
                }
                #if os(macOS)
                .pickerStyle(.menu)
                .frame(width: 100)
                #else
                .pickerStyle(.segmented)
                .frame(width: 150)
                #endif
            }

            LabeledContent("大图预览画质") {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.zoomQuality },
                    set: { try? userSettingStore.setZoomQuality($0) }
                )) {
                    Text("中等").tag(0)
                    Text("大图").tag(1)
                    Text("原图").tag(2)
                }
                #if os(macOS)
                .pickerStyle(.menu)
                .frame(width: 100)
                #else
                .pickerStyle(.segmented)
                .frame(width: 150)
                #endif
            }

            LabeledContent("多页插画预取") {
                Picker("", selection: Binding(
                    get: { userSettingStore.userSetting.listMultiPagePrefetchCount },
                    set: { try? userSettingStore.setListMultiPagePrefetchCount($0) }
                )) {
                    Text("不额外预取").tag(0)
                    Text("前 2 页").tag(2)
                    Text("前 3 页").tag(3)
                    Text("前 5 页").tag(5)
                    Text("前 8 页").tag(8)
                    Text("前 10 页").tag(10)
                    Text("全部页").tag(-1)
                }
                .tint(.secondary)
#if os(macOS)
                .pickerStyle(.menu)
                .frame(width: 100)
#endif
            }

            Toggle(String(localized: "允许低画质过渡与回退"), isOn: Binding(
                get: { userSettingStore.userSetting.progressiveQualityFallback },
                set: { try? userSettingStore.setProgressiveQualityFallback($0) }
            ))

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

            LabeledContent("默认启动标签页") {
                Picker("", selection: Binding(
                    get: { NavigationItem(rawValue: userSettingStore.userSetting.defaultTab) ?? .recommend },
                    set: { try? userSettingStore.setDefaultTab($0) }
                )) {
                    ForEach(availableMainItems) { item in
                        Text(item.title).tag(item)
                    }
                }
                .tint(.secondary)
                #if os(macOS)
                .pickerStyle(.menu)
                #endif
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
                #if os(macOS)
                .pickerStyle(.menu)
                #endif
            }

            Toggle(String(localized: "热门排序时显示收藏数"), isOn: Binding(
                get: { userSettingStore.userSetting.showSearchPopularBookmarkCount },
                set: { try? userSettingStore.setShowSearchPopularBookmarkCount($0) }
            ))
            .toggleStyle(.switch)

            Toggle(String(localized: "默认私密收藏"), isOn: Binding(
                get: { userSettingStore.userSetting.defaultPrivateLike },
                set: { try? userSettingStore.setDefaultPrivateLike($0) }
            ))
            .toggleStyle(.switch)
        } header: {
            Text("通用")
        } footer: {
            Text("中等画质节省流量，大图画质更清晰，原图画质最高清（可能消耗更多流量）。开启默认私密收藏后，收藏作品时将默认为非公开状态。")
        }
    }
    #if os(iOS)
    private var appearanceSection: some View {
        Section {
            NavigationLink(value: PixivNavigationRoute.profile(.appearance)) {
                Text("外观")
            }
        } header: {
            Text("外观")
        }
    }

    private var filterSection: some View {
        Section {
            NavigationLink(value: PixivNavigationRoute.profile(.privacy)) {
                Text("过滤")
            }

            NavigationLink(value: PixivNavigationRoute.profile(.blockSettings)) {
                Text("屏蔽")
            }
        } header: {
            Text("过滤与屏蔽")
        }
    }

    private var featureSection: some View {
        Section {
            NavigationLink(value: PixivNavigationRoute.profile(.translationSettings)) {
                Text("翻译")
            }

            NavigationLink(value: PixivNavigationRoute.profile(.tagCustomizationSettings)) {
                Text("标签与别名")
            }

            NavigationLink(value: PixivNavigationRoute.profile(.syncSettings)) {
                Text("同步")
            }

            NavigationLink(value: PixivNavigationRoute.profile(.downloadSettings)) {
                Text("下载")
            }

            NavigationLink(value: PixivNavigationRoute.profile(.networkSettings)) {
                Text("网络")
            }
        } header: {
            Text("功能")
        }
    }

    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                showingResetAlert = true
            } label: {
                HStack {
                    Spacer()
                    Text("重置所有设置")
                    Spacer()
                }
            }
        }
    }
    #endif

    private var aboutSection: some View {
        Group {
            Section {
                #if os(macOS)
                Button("重置所有设置") {
                    showingResetAlert = true
                }
                .buttonStyle(.link)
                #endif
            }
        }
    }
}

#Preview {
    NavigationStack {
        ProfileSettingView(isPresented: .constant(false))
    }
    .frame(maxWidth: 600)
}
