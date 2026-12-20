import SwiftUI

struct NovelWaterfallView: View {
    let novels: [Novel]
    let pager: FeedPagination<String>
    let load: @MainActor (Bool) async -> Void
    @Environment(UserSettingStore.self) var settingStore

    private var filteredNovels: [Novel] {
        settingStore.filterNovels(novels)
    }

    var body: some View {
        VStack(spacing: 12) {
            if pager.isLoading && novels.isEmpty {
                SkeletonNovelWaterfallGrid(columnCount: 2, itemCount: 4)
            } else if novels.isEmpty && pager.next == nil && pager.error == nil {
                VStack(spacing: 12) {
                    Image(systemName: "book.closed").font(.system(size: 48)).foregroundColor(.secondary)
                    Text(String(localized: "暂无小说作品")).font(.headline).foregroundColor(.secondary)
                    Text(String(localized: "该作者还没有发布小说")).font(.caption).foregroundColor(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 200).padding()
            } else {
                LazyVStack(spacing: 12) {
                    ForEach(filteredNovels) { novel in
                        NovelRowView(novel: novel)
                    }
                }
            }
            FeedFooter(pager: pager, count: filteredNovels.count, load: load)
        }
        .padding(.horizontal, 12)
    }
}

struct NovelRowView: View {
    let novel: Novel

    var body: some View {
        NovelDetailNavigationLink(novel: novel) {
            NovelInfoTableRow(
                novel: novel,
                detailStyle: .metrics
            )
        }
        .buttonStyle(.plain)
    }
}

#Preview {
    NavigationStack {
        ScrollView {
            NovelWaterfallView(
                novels: [
                    Novel(
                        id: 1,
                        title: "测试小说标题",
                        caption: "测试简介",
                        restrict: 0,
                        xRestrict: 0,
                        isOriginal: true,
                        imageUrls: ImageUrlsDTO(
                            squareMedium: "https://i.pximg.net/c/160x160_90_a2_g5.jpg",
                            medium: "https://i.pximg.net/c/540x540_90/img-master/d/2023/12/15/12/34/56/999999_p0.jpg",
                            large: "https://i.pximg.net/img-master/d/2023/12/15/12/34/56/999999_p0_master1200.jpg"
                        ),
                        createDate: "2023-12-15T00:00:00+09:00",
                        tags: [
                            NovelTag(name: "原创", translatedName: nil, addedByUploadedUser: true),
                            NovelTag(name: "ファンタジー", translatedName: "奇幻", addedByUploadedUser: true)
                        ],
                        pageCount: 1,
                        textLength: 15000,
                        user: UserDTO(
                            profileImageUrls: ProfileImageUrlsDTO(
                                px50x50: "https://i.pximg.net/c/50x50/profile/img/2024/01/01/00/00/00/123456_p0.jpg"
                            ),
                            id: StringIntValue.string("1"),
                            name: "测试作者",
                            account: "test_user",
                            mailAddress: nil,
                            isPremium: nil,
                            xRestrict: nil,
                            isMailAuthorized: nil,
                            requirePolicyAgreement: nil,
                            isAcceptRequest: nil,
                            isFollowed: nil
                        ),
                        series: nil,
                        isBookmarked: false,
                        totalBookmarks: 123,
                        totalView: 4567,
                        visible: true,
                        isMuted: false,
                        isMypixivOnly: false,
                        isXRestricted: false,
                        novelAIType: 0
                    )
                ],
                pager: FeedPagination<String>(),
                load: { _ in }
            )
        }
    }
}
