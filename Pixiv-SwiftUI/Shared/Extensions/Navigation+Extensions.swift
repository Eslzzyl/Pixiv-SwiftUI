import SwiftUI
#if os(iOS)
import UIKit
#endif

@MainActor
func isPresentationActive(scenePhase: ScenePhase) -> Bool {
    #if os(iOS)
    UIApplication.shared.applicationState == .active
    #else
    scenePhase == .active
    #endif
}

extension View {
    /// 注册应用内统一导航目的地。
    func pixivNavigationDestinations(using navigationRouter: PixivNavigationRouter) -> some View {
        self
            .navigationDestination(for: PixivNavigationRoute.self) { route in
                PixivNavigationDestination(route: route)
                    .environment(\.pixivNavigationRouter, navigationRouter)
            }
    }
}

struct PixivNavigationStack<Content: View>: View {
    @State private var navigationRouter = PixivNavigationRouter()
    private let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        @Bindable var navigationRouter = navigationRouter

        return NavigationStack(path: $navigationRouter.path) {
            content()
                .pixivNavigationDestinations(using: navigationRouter)
                .environment(\.pixivNavigationRouter, navigationRouter)
        }
        .onReceive(NotificationCenter.default.publisher(for: .accountDidChange)) { _ in
            navigationRouter.popToRoot()
        }
    }
}

private struct PixivNavigationDestination: View {
    let route: PixivNavigationRoute

    @ViewBuilder
    var body: some View {
        switch route {
        case .illust(let target, let transitionNamespace, let transitionSource):
            IllustDetailBrowserView(
                target: target,
                transitionNamespace: transitionNamespace,
                transitionSource: transitionSource
            )
        case .novel(let id):
            NovelLoaderView(novelId: id)
        case .novelDetail(let novel, let transitionNamespace):
            NovelDetailView(novel: novel)
                .pixivDetailTransition(sourceID: novel.id, namespace: transitionNamespace)
        case .user(let id):
            UserDetailView(userId: id)
        case .illustLoader(let id):
            IllustLoaderView(illustId: id)
        case .novelLoader(let id):
            NovelLoaderView(novelId: id)
        case .novelReader(let id):
            NovelReaderView(novelId: id)
        case .illustSeries(let id):
            IllustSeriesView(seriesId: id)
        case .novelSeries(let id):
            NovelSeriesView(seriesId: id)
        case .search(let target):
            SearchResultView(
                word: target.word,
                preloadToken: target.preloadToken,
                originalWord: target.originalWord
            )
        case .recommendByTag(let target):
            RecommendByTagView(target: target)
        case .discovery:
            DiscoveryView()
        case .discoveryArtwork(let request):
            DiscoveryDetailView(request: request)
        case .novelRanking(let type):
            NovelRankingPage(initialMode: type.mode)
        case .illustRanking(let type):
            IllustRankingPage(initialMode: type.mode)
        case .spotlightList:
            SpotlightListView()
        case .spotlightArticle(let article):
            SpotlightDetailView(article: article)
        case .spotlightRelatedArticle(let article):
            SpotlightDetailView(
                article: SpotlightArticle(
                    id: article.id,
                    title: article.title,
                    pureTitle: article.title,
                    thumbnail: article.thumbnail,
                    articleUrl: article.articleUrl,
                    publishDate: article.publishDate ?? .distantPast,
                    category: article.category
                )
            )
        case .sauceNao(let requestID):
            SauceNaoResultListView(requestId: requestID)
        case .followingList(let userID):
            FollowingListView(store: FollowingListStore(), userId: userID)
        case .recommendedArtists:
            RecommendedUsersListView()
        case .novelList(let listType):
            NovelListPage(listType: listType)
        case .favoriteTags:
            FavoriteTagsView()
        case .deletedBookmark(let illustID, let ownerID):
            if let cache = BookmarkCacheStore.shared.getCacheRecord(illustId: illustID, ownerId: ownerID) {
                DeletedBookmarkDetailView(cache: cache)
            } else {
                ContentUnavailableView(
                    "缓存记录不可用",
                    systemImage: "exclamationmark.triangle",
                    description: Text("无法打开已删除的收藏记录")
                )
            }
        case .profile(let destination):
            switch destination {
            case .userDetail(let userID):
                UserDetailView(userId: userID)
            case .browseHistory:
                BrowseHistoryView()
            case .settings:
                ProfileSettingView(isPresented: .constant(false))
            case .downloadTasks:
                DownloadTasksView()
            case .blockSettings:
                BlockSettingView()
            case .translationSettings:
                TranslationSettingView()
            case .tagCustomizationSettings:
                TagCustomizationSettingsView()
            case .syncSettings:
                WebDAVSyncSettingsView()
            case .downloadSettings:
                DownloadSettingView()
            case .networkSettings:
                NetworkSettingsView()
            case .dataExport:
                DataExportView()
            case .about:
                AboutSettingsView()
            case .appearance:
                ThemeSettingsView()
            case .privacy:
                PrivacySettingsView()
            }
        }
    }
}

extension View {
    @ViewBuilder
    func pixivDetailTransitionSource(sourceID: some Hashable, namespace: Namespace.ID) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            matchedTransitionSource(id: sourceID, in: namespace)
        } else {
            self
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func pixivDetailTransition(sourceID: some Hashable, namespace: Namespace.ID?) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *), let namespace {
            navigationTransition(.zoom(sourceID: sourceID, in: namespace))
        } else {
            self
        }
        #else
        self
        #endif
    }
}

extension Binding where Value == Bool {
    func preservingSheetPresentation(while scenePhase: ScenePhase) -> Binding<Bool> {
        Binding(
            get: { wrappedValue },
            set: { newValue in
                if newValue || isPresentationActive(scenePhase: scenePhase) {
                    wrappedValue = newValue
                }
            }
        )
    }
}
