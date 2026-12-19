#if os(iOS)
import SwiftUI
import Kingfisher

struct ProfilePanelView: View {
    @Bindable var accountStore: AccountStore
    let parentNavigationRouter: PixivNavigationRouter?
    @Environment(UserSettingStore.self) var userSettingStore
    @Environment(ThemeManager.self) var themeManager
    @Environment(\.scenePhase) private var scenePhase
    @Binding var isPresented: Bool
    @State private var showingExportSheet = false
    @State private var showingLogoutAlert = false
    @State private var showingClearCacheAlert = false
    @State private var switchingAccountId: String?
    @State private var accountSwitchError: AppError?
    @State private var refreshTokenToExport: String = ""
    @State private var cacheSize: String = "计算中..."
    @State private var navigationRouter = PixivNavigationRouter()
    @SceneStorage("pixiv.profile.authSheet.presented") private var showingAuthView = false
    @State private var loginWebViewItem: LoginWebViewItem?
    @State private var showingManualPHPSESSIDAlert = false
    @State private var manualPHPSESSIDInput = ""

    init(
        accountStore: AccountStore,
        isPresented: Binding<Bool>,
        parentNavigationRouter: PixivNavigationRouter? = nil
    ) {
        self.accountStore = accountStore
        self._isPresented = isPresented
        self.parentNavigationRouter = parentNavigationRouter
    }

    var body: some View {
        @Bindable var navigationRouter = navigationRouter

        return NavigationStack(path: $navigationRouter.path) {
            Form {
                if accountStore.isLoggedIn, let account = accountStore.currentAccount {
                    Section {
                        headerView(account: account)
                    }

                    Section {
                        Button {
                            navigateOnParent(.profile(.browseHistory))
                        } label: {
                            HStack {
                                Label("历史", systemImage: "clock")
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        NavigationLink(value: PixivNavigationRoute.profile(.downloadTasks)) {
                            Label("下载", systemImage: "arrow.down.circle")
                        }

                        NavigationLink(value: PixivNavigationRoute.profile(.dataExport)) {
                            Label("数据导入/导出", systemImage: "square.and.arrow.down.on.square")
                        }

                        NavigationLink(value: PixivNavigationRoute.profile(.settings)) {
                            Label("设置", systemImage: "gearshape")
                        }
                    }

                    Section("账户信息") {
                        HStack {
                            Label("用户 ID", systemImage: "person.badge.shield.checkmark")
                            Spacer()
                            Text(account.userId)
                                .foregroundColor(.secondary)
                            Button(action: { copyToClipboard(account.userId) }) {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                        }

                        if !account.mailAddress.isEmpty {
                            HStack {
                                Label("邮箱", systemImage: "envelope")
                                Spacer()
                                Text(account.mailAddress)
                                    .foregroundColor(.secondary)
                                Button(action: { copyToClipboard(account.mailAddress) }) {
                                    Image(systemName: "doc.on.doc")
                                }
                                .buttonStyle(.borderless)
                            }
                        }

                        Button(action: {
                            refreshTokenToExport = account.refreshToken
                            showingExportSheet = true
                        }) {
                            Label("导出 Token", systemImage: "key")
                        }
                    }

                    Section("Web API 登录状态") {
                        if accountStore.isWebLoggedIn {
                            LabeledContent {
                                HStack(spacing: 4) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                    Text("已登录")
                                        .foregroundStyle(.secondary)
                                }
                            } label: {
                                Label("Web API", systemImage: "globe")
                            }

                            Button(role: .destructive, action: {
                                accountStore.updateCurrentAccountAjaxCookies(
                                    phpSessId: nil,
                                    yuidB: nil,
                                    pAbDId: nil,
                                    pAbId: nil,
                                    pAbId2: nil
                                )
                            }) {
                                Label("登出 Web API", systemImage: "rectangle.portrait.and.arrow.right")
                            }
                            .tint(.red)
                        } else {
                            LabeledContent {
                                HStack(spacing: 4) {
                                    Image(systemName: "xmark.circle")
                                        .foregroundStyle(.secondary)
                                    Text("未登录")
                                        .foregroundStyle(.secondary)
                                }
                            } label: {
                                Label("Web API", systemImage: "globe")
                            }

                            Button(action: {
                                let codeVerifier = PKCEHelper.generateCodeVerifier()
                                let codeChallenge = PKCEHelper.generateCodeChallenge(codeVerifier: codeVerifier)
                                let urlString = "https://app-api.pixiv.net/web/v1/login?code_challenge=\(codeChallenge)&code_challenge_method=S256&client=pixiv-android"
                                if let url = URL(string: urlString) {
                                    self.loginWebViewItem = LoginWebViewItem(url: url)
                                }
                            }) {
                                Label("通过网页登录", systemImage: "safari")
                            }

                            Button(action: {
                                showingManualPHPSESSIDAlert = true
                            }) {
                                Label("手动输入 PHPSESSID", systemImage: "keyboard")
                            }
                        }
                    }

                    Section("切换账号") {
                        ForEach(accountStore.accounts) { acc in
                            Button(action: {
                                switchAccount(acc)
                            }) {
                                HStack {
                                    AnimatedAvatarImage(urlString: acc.userImage, size: 32)

                                    VStack(alignment: .leading) {
                                        Text(acc.name)
                                            .font(.body)
                                        Text("@\(acc.account)")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }

                                    Spacer()

                                    if switchingAccountId == acc.userId {
                                        ProgressView()
                                            .tint(themeManager.currentColor)
                                            .accessibilityLabel("正在切换")
                                    } else if acc.userId == account.userId {
                                        Image(systemName: "checkmark")
                                            .foregroundColor(themeManager.currentColor)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(switchingAccountId != nil)
                        }
                        .disabled(switchingAccountId != nil)

                        Button(action: { showingAuthView = true }) {
                            Label("登录另一个账号...", systemImage: "person.badge.plus")
                        }
                    }

                     Section("通用") {
                         HStack {
                             Label("图片缓存", systemImage: "photo")
                             Spacer()
                             Text(cacheSize)
                                 .foregroundColor(.secondary)
                             Button(action: { showingClearCacheAlert = true }) {
                                 Image(systemName: "trash")
                             }
                             .buttonStyle(.borderless)
                         }

                         NavigationLink(value: PixivNavigationRoute.profile(.about)) {
                             Label("关于", systemImage: "info.circle")
                         }

                         Button(role: .destructive, action: { showingLogoutAlert = true }) {
                             Label("登出", systemImage: "power.circle.fill")
                         }
                         .tint(.red)
                     }
                } else {
                    guestContent
                }
            }
            .navigationTitle(accountStore.isLoggedIn ? "我的" : "设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: { isPresented = false }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .medium))
                    }
                    .buttonStyle(.plain)
                }
            }
            .sheet(isPresented: $showingExportSheet) {
                ExportTokenSheet(token: refreshTokenToExport) {
                    copyToClipboard(refreshTokenToExport)
                }
            }
            .sheet(isPresented: $showingAuthView.preservingSheetPresentation(while: scenePhase)) {
                AuthView(accountStore: accountStore, onGuestMode: nil)
            }
            .sheet(item: $loginWebViewItem.preservingSheetPresentation(while: scenePhase)) { item in
                    NavigationStack {
                        LoginWebView(
                            url: item.url,
                            onCallback: { _, cookies in
                                loginWebViewItem = nil
                                var phpSessId: String?
                                var yuidB: String?
                                var pAbDId: String?
                                var pAbId: String?
                                var pAbId2: String?

                                for cookie in cookies where cookie.domain.contains("pixiv.net") {
                                    switch cookie.name {
                                    case "PHPSESSID":
                                        if cookie.value.contains("_") {
                                            phpSessId = cookie.value
                                        }
                                    case "yuid_b": yuidB = cookie.value
                                    case "p_ab_d_id": pAbDId = cookie.value
                                    case "p_ab_id": pAbId = cookie.value
                                    case "p_ab_id_2": pAbId2 = cookie.value
                                    default: break
                                    }
                                }

                                accountStore.updateCurrentAccountAjaxCookies(
                                    phpSessId: phpSessId,
                                    yuidB: yuidB,
                                    pAbDId: pAbDId,
                                    pAbId: pAbId,
                                    pAbId2: pAbId2
                                )
                            },
                            onError: { error in
                                loginWebViewItem = nil
                                accountStore.error = AppError.authenticationError(error.localizedDescription)
                            }
                        )
                        .navigationTitle(String(localized: "登录 Pixiv Web"))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(String(localized: "取消")) {
                                    loginWebViewItem = nil
                                }
                            }
                        }
                    }
                }
            .alert("确认登出", isPresented: $showingLogoutAlert) {
                Button("取消", role: .cancel) { }
                Button("登出", role: .destructive) {
                    logout()
                }
            } message: {
                Text("您确定要退出当前账号吗？")
            }
            .alert("确认清空缓存", isPresented: $showingClearCacheAlert) {
                Button("取消", role: .cancel) { }
                Button("清空", role: .destructive) {
                    Task { await clearCache() }
                }
            } message: {
                Text("您确定要清空所有图片缓存吗？此操作不可撤销。")
            }
            .alert("输入 PHPSESSID", isPresented: $showingManualPHPSESSIDAlert) {
                TextField("PHPSESSID (需包含下划线)", text: $manualPHPSESSIDInput)
                Button("确定") {
                    if !manualPHPSESSIDInput.isEmpty {
                        accountStore.updateCurrentAccountAjaxCookies(
                            phpSessId: manualPHPSESSIDInput,
                            yuidB: nil,
                            pAbDId: nil,
                            pAbId: nil,
                            pAbId2: nil
                        )
                        manualPHPSESSIDInput = ""
                    }
                }
                Button("取消", role: .cancel) {
                    manualPHPSESSIDInput = ""
                }
            } message: {
                Text("通过手动输入 Cookie 中的 PHPSESSID 字段来登录 Web API。")
            }
            .task {
                await loadCacheSize()
            }
            .pixivNavigationDestinations(using: navigationRouter)
            .onChange(of: accountStore.accountGeneration) { _, _ in
                navigationRouter.popToRoot()
            }
            .environment(\.pixivNavigationRouter, navigationRouter)
        }
        .tint(themeManager.currentColor)
        .presentationDetents([.large])
        .alert("切换账号失败", isPresented: Binding(
            get: { accountSwitchError != nil },
            set: { if !$0 { accountSwitchError = nil } }
        )) {
            Button("好", role: .cancel) { accountSwitchError = nil }
        } message: {
            Text(accountSwitchError?.localizedDescription ?? "请稍后重试")
        }
    }

    @ViewBuilder
    private var guestContent: some View {
        Section {
            HStack(spacing: 16) {
                Image(systemName: "person.circle.fill")
                    .font(.system(size: 60))
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 4) {
                    Text("游客")
                        .font(.headline)
                    Text("登录以同步收藏和关注")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                Button("登录") {
                    showingAuthView = true
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.vertical, 8)
        }

        if !accountStore.accounts.isEmpty {
            Section("切换账号") {
                ForEach(accountStore.accounts) { acc in
                    Button(action: {
                        switchAccount(acc)
                    }) {
                        HStack {
                            AnimatedAvatarImage(urlString: acc.userImage, size: 32)

                            VStack(alignment: .leading) {
                                Text(acc.name)
                                    .font(.body)
                                Text("@\(acc.account)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if switchingAccountId == acc.userId {
                                ProgressView()
                                    .accessibilityLabel("正在切换")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(switchingAccountId != nil)
                }
            }
        }

        Section {
            NavigationLink(value: PixivNavigationRoute.profile(.settings)) {
                Label("设置", systemImage: "gearshape")
            }

            HStack {
                Label("图片缓存", systemImage: "photo")
                Spacer()
                Text(cacheSize)
                    .foregroundColor(.secondary)
                Button(action: { showingClearCacheAlert = true }) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func switchAccount(_ account: AccountPersist) {
        guard switchingAccountId == nil else { return }
        let current = accountStore.isLoggedIn ? accountStore.currentAccount : nil
        guard current?.userId != account.userId else { return }
        switchingAccountId = account.userId
        Task { @MainActor in
            defer { switchingAccountId = nil }
            do throws(AppError) {
                try await accountStore.switchAccount(account)
            } catch {
                accountSwitchError = error
            }
        }
    }

    private func navigateOnParent(_ route: PixivNavigationRoute) {
        isPresented = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            parentNavigationRouter?.push(route)
        }
    }

    private func headerView(account: AccountPersist) -> some View {
        Button(action: {
            navigateOnParent(.user(id: account.userId))
        }) {
            HStack(spacing: 16) {
                AnimatedAvatarImage(urlString: account.userImage, size: 60, expiration: DefaultCacheExpiration.myAvatar)

                VStack(alignment: .leading, spacing: 4) {
                    Text(account.name.isEmpty ? "Pixiv 用户" : account.name)
                        .font(.headline)

                    Text("@\(account.account)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    if account.isPremium == 1 {
                        Text("PREMIUM")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                LinearGradient(colors: [.orange, .yellow], startPoint: .leading, endPoint: .trailing)
                            )
                            .clipShape(Capsule())
                    }
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
    }

    private func logout() {
        Task {
            try? await accountStore.logout()
        }
    }

    private func loadCacheSize() async {
        do {
            let size = try await Kingfisher.ImageCache.default.diskStorageSize
            cacheSize = formatSize(Int(size))
        } catch {
            cacheSize = "获取失败"
        }
    }

    private func clearCache() async {
        Kingfisher.ImageCache.default.clearMemoryCache()
        await Kingfisher.ImageCache.default.clearDiskCache()
        await loadCacheSize()
    }

    private func formatSize(_ bytes: Int) -> String {
        let mb = Double(bytes) / 1024 / 1024
        if mb > 1024 {
            return String(format: "%.2f GB", mb / 1024)
        } else {
            return String(format: "%.2f MB", mb)
        }
    }

    private func copyToClipboard(_ text: String) {
        UIPasteboard.general.string = text
    }
}

struct ExportTokenSheet: View {
    let token: String
    let onCopy: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(ThemeManager.self) var themeManager
    @State private var isCopied = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: "key.fill")
                    .font(.system(size: 48))
                    .foregroundColor(themeManager.currentColor)
                    .padding(.top, 32)

                Text("Refresh Token")
                    .font(.headline)

                Text("此 Token 用于重新登录，请妥善保管")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                ScrollView {
                    Text(token)
                        .font(.system(.caption, design: .monospaced))
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(white: 0.95))
                        .cornerRadius(8)
                }
                .frame(maxHeight: 150)

                Button(action: {
                    onCopy()
                    isCopied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { isCopied = false }
                }) {
                    Label(isCopied ? "已复制" : "复制 Token", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(isCopied ? Color.green : themeManager.currentColor)
                        .cornerRadius(12)
                        .foregroundColor(.white)
                }
                .disabled(isCopied)

                Spacer()
            }
            .padding()
            .background(Color(.systemBackground))
            .navigationTitle("导出 Token")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
#endif
