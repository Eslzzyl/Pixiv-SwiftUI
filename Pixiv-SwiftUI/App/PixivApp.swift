import SwiftData
import SwiftUI
import Kingfisher
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

#if os(macOS)
class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return UserDefaults.standard.bool(forKey: "quit_after_window_closed")
    }

    func applicationWillTerminate(_ notification: Notification) {
        LogStore.shared.flush()
        LogStore.shared.markSessionSuspended()
    }
}
#endif

@main
struct PixivApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #endif

    @Environment(\.scenePhase) private var scenePhase
    @State private var initializer = AppInitializer.shared
    @State private var pendingUpdateInfo: AppUpdateInfo?

    var body: some Scene {
        WindowGroup(id: "main") {
            ZStack {
                if let initializationError = initializer.initializationError {
                    DataStoreUnavailableView(message: initializationError.localizedDescription)
                } else if initializer.isLaunching || initializer.accountStore == nil {
                    LaunchScreenView()
                } else {
                    ContentView()
                        .environment(initializer.accountStore ?? AccountStore.shared)
                        .environment(initializer.illustStore ?? IllustStore.shared)
                        .environment(initializer.userSettingStore ?? UserSettingStore.shared)
                        .environment(ThemeManager.shared)
                        .environment(BookmarkActionService.shared)
                        .environment(BookmarkActionService.shared)
                        .modelContainer(initializer.modelContainer ?? DataContainer.shared.modelContainer)
                }
            }
            .withGlobalToast()
            .sheet(item: $pendingUpdateInfo) { info in
                    UpdateAvailableSheet(updateInfo: info, isPresented: Binding(
                        get: { pendingUpdateInfo != nil },
                        set: { if !$0 { pendingUpdateInfo = nil } }
                    ), onSkip: {
                        UpdateChecker.shared.skipVersion(info.version)
                    })
                }
            .onReceive(NotificationCenter.default.publisher(for: .init("ShowUpdateNotification"))) { notification in
                if let info = notification.object as? AppUpdateInfo {
                    pendingUpdateInfo = info
                }
            }
            .task {
                _ = LogStore.shared
                await initializer.performInitialization()
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active:
                    AppLog.general.info("scenePhase: active")
                    LogStore.shared.markSessionActive()
                case .background:
                    AppLog.general.info("scenePhase: background")
                    if !initializer.isLaunching {
                        FavoriteTagsStore.shared.cancelChecks()
                    }
                    LogStore.shared.flush()
                    LogStore.shared.markSessionSuspended()
                case .inactive:
                    LogStore.shared.flush()
                @unknown default:
                    break
                }
            }
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                handleMemoryWarning()
            }
            #endif
            #if os(macOS)
            .frame(minWidth: 1000, minHeight: 700)
            #endif
        }
        .commands {
            if let accountStore = initializer.accountStore {
                AppCommands(accountStore: accountStore)
            }
        }
        #if os(macOS)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        #endif

        #if os(macOS)
        WindowGroup(id: "illust-detail", for: Int.self) { $id in
            if let id = id {
                IllustWindowRootView(illustID: id)
                    .environment(AccountStore.shared)
                    .environment(IllustStore.shared)
                    .environment(UserSettingStore.shared)
                    .environment(ThemeManager.shared)
                        .environment(BookmarkActionService.shared)
                    .modelContainer(DataContainer.shared.modelContainer)
                    .withGlobalToast()
            }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)

        WindowGroup(id: "novel-detail", for: Int.self) { $id in
            if let id = id {
                NovelWindowRootView(novelID: id)
                    .environment(AccountStore.shared)
                    .environment(IllustStore.shared)
                    .environment(UserSettingStore.shared)
                    .environment(ThemeManager.shared)
                        .environment(BookmarkActionService.shared)
                    .modelContainer(DataContainer.shared.modelContainer)
                    .withGlobalToast()
            }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)

        WindowGroup(id: "settings") {
            SettingsContainerView()
                .environment(AccountStore.shared)
                .environment(UserSettingStore.shared)
                .environment(ThemeManager.shared)
                        .environment(BookmarkActionService.shared)
                .modelContainer(DataContainer.shared.modelContainer)
                .withGlobalToast()
                .frame(minWidth: 600, minHeight: 500)
        }
        .defaultSize(width: 600, height: 500)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        #endif
    }

    /// 收到内存警告时清理 Kingfisher 等内存缓存
    private func handleMemoryWarning() {
        ImageCache.default.clearMemoryCache()
        BookmarkCacheService.shared.getCache()?.clearMemoryCache()
        IllustStore.shared.clearMemoryCache()
        NovelStore.shared.clearMemoryCache()
        SearchStore.shared.clearMemoryCache()
    }
}

struct ContentView: View {
    @AppStorage("has_completed_onboarding_v1") private var hasCompletedOnboarding: Bool = false
    @Environment(AccountStore.self) var accountStore
    @Environment(UserSettingStore.self) var userSettingStore
    @Environment(ToastPresenter.self) var toast
    #if os(iOS)
    @State private var showAuthView = false
    @SceneStorage("pixiv.authSheet.presented") private var authSheetWasPresented = false
    #endif
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif

    var body: some View {
        Group {
            if !hasCompletedOnboarding && !accountStore.isLoggedIn {
                OnboardingLandingView(isCompleted: $hasCompletedOnboarding)
            } else if !accountStore.hasAttemptedLogin {
                AuthView(accountStore: accountStore, onGuestMode: {
                    accountStore.markLoginAttempted()
                })
            } else {
                Group {
                    #if os(macOS)
                    MainSplitView(accountStore: accountStore)
                    #else
                    MainTabView(accountStore: accountStore)
                    #endif
                }
                .preferredColorScheme(
                    userSettingStore.userSetting.colorSchemeMode == 1 ? .light :
                    userSettingStore.userSetting.colorSchemeMode == 2 ? .dark : nil
                )
            }
        }
        .onChange(of: accountStore.showTokenRefreshFailedToast) { _, newValue in
            if newValue {
                toast.show("登录状态已过期，请重新登录", duration: 3.0)
                accountStore.showTokenRefreshFailedToast = false
            }
        }
        .animation(.easeInOut(duration: 0.3), value: hasCompletedOnboarding)
        .animation(.easeInOut(duration: 0.3), value: accountStore.isLoggedIn)
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accountStore.reloadCredentialsIfNeeded()
            if accountStore.isLoggedIn {
                Task {
                    await accountStore.refreshTokenIfExpired()
                }
            }
        }
        #endif
        #if os(iOS)
        .sheet(isPresented: authSheetPresentation) {
            AuthView(accountStore: accountStore, onGuestMode: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: .showLoginSheet)) { _ in
            showAuthView = true
            authSheetWasPresented = true
        }
        .onAppear {
            if authSheetWasPresented {
                showAuthView = true
            }
            updateAppPreviewProtection()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                if authSheetWasPresented {
                    showAuthView = true
                }
                accountStore.reloadCredentialsIfNeeded()
                if accountStore.isLoggedIn {
                    Task {
                        await accountStore.refreshTokenIfExpired()
                    }
                }
            }
            updateAppPreviewProtection()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            accountStore.reloadCredentialsIfNeeded()
            if accountStore.isLoggedIn {
                Task {
                    await accountStore.refreshTokenIfExpired()
                }
            }
        }
        .onChange(of: userSettingStore.userSetting.blurAppPreviewInBackground) { _, _ in
            updateAppPreviewProtection()
        }
        .onDisappear {
            AppPreviewPrivacyManager.shared.removeAllOverlays()
        }
        #endif
    }

    #if os(iOS)
    private func updateAppPreviewProtection() {
        AppPreviewPrivacyManager.shared.updateProtection(
            isEnabled: userSettingStore.userSetting.blurAppPreviewInBackground,
            scenePhase: scenePhase
        )
    }
    private var authSheetPresentation: Binding<Bool> {
        Binding(
            get: { showAuthView },
            set: { newValue in
                if newValue {
                    showAuthView = true
                    authSheetWasPresented = true
                } else if isPresentationActive(scenePhase: scenePhase) {
                    showAuthView = false
                    authSheetWasPresented = false
                }
            }
        )
    }
    #endif

}

private struct DataStoreUnavailableView: View {
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label("无法打开本地数据", systemImage: "externaldrive.badge.xmark")
        } description: {
            Text(message)
        }
    }
}

#Preview {
    ContentView()
        .environment(AccountStore.shared)
        .environment(IllustStore())
        .environment(UserSettingStore())
}
