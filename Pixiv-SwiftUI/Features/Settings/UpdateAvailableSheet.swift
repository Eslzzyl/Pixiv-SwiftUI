import SwiftUI
import MarkdownUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

struct UpdateAvailableSheet: View {
    let updateInfo: AppUpdateInfo
    @Binding var isPresented: Bool
    let onSkip: () -> Void

    @State private var history = UpdateReleaseHistory.Snapshot()
    @State private var historyFailed = false
    @State private var retryCount = 0

    private var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    var body: some View {
        Group {
            #if os(iOS)
            NavigationStack {
                sheetContent
                    .navigationTitle("发现新版本")
                    .toolbarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(role: .cancel) {
                                isPresented = false
                            } label: {
                                Label("关闭", systemImage: "xmark")
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
            }
            #else
            sheetContent
                .overlay(alignment: .topTrailing) {
                    Button {
                        isPresented = false
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                    .padding(8)
                }
                .frame(width: 420, height: 450)
            #endif
        }
        .withGlobalToast()
        .task(id: "\(isPresented)-\(retryCount)") {
            guard isPresented,
                  ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else { return }
            await loadHistory()
        }
    }

    private var sheetContent: some View {
        VStack(spacing: 20) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 50))
                .foregroundStyle(.blue)

            #if os(macOS)
            Text("发现新版本")
                .font(.title2)
                .fontWeight(.semibold)
            #endif

            VStack(spacing: 4) {
                Text("v\(currentVersion) → v\(updateInfo.version)")
                    .font(.headline)
                Text(history.isComplete
                     ? String(localized: "有 \(history.releases.count + 1) 个版本更新")
                     : String(localized: "发现新版本"))
                    .font(.caption)
            }
            .foregroundStyle(.secondary)

            ScrollView {
                changelogContent
            }
            #if os(macOS)
            .frame(maxHeight: 200)
            #endif

            VStack(spacing: 12) {
                Button {
                    if let url = URL(string: updateInfo.releaseUrl) {
                        #if os(macOS)
                        NSWorkspace.shared.open(url)
                        #else
                        UIApplication.shared.open(url)
                        #endif
                    }
                    isPresented = false
                } label: {
                    Text("查看更新")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                HStack(spacing: 12) {
                    if let downloadUrl = updateInfo.downloadUrl {
                        UpdateDownloadCopyButton(downloadUrl: downloadUrl)
                    }

                    Button {
                        onSkip()
                        isPresented = false
                    } label: {
                        Text("跳过此版本")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(30)
    }

    private var changelogContent: some View {
        LazyVStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                releaseHeading(version: updateInfo.version, date: history.latestPublishedAt)
                Markdown(history.latestNotes ?? updateInfo.releaseNotes)
                    .markdownTheme(.gitHub)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ForEach(history.releases) { release in
                VStack(alignment: .leading, spacing: 8) {
                    Divider()
                    releaseHeading(version: release.version, date: release.publishedAt)
                    Markdown(release.notes)
                        .markdownTheme(.gitHub)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            historyStatus
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func releaseHeading(version: String, date: Date?) -> some View {
        HStack {
            Text("v\(version)")
                .font(.headline)
            Spacer()
            if let date {
                Text(date, format: .dateTime.year().month().day())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var historyStatus: some View {
        HStack(spacing: 8) {
            if historyFailed {
                Text("部分更新日志加载失败")
                    .foregroundStyle(.secondary)
                Button("重试") {
                    retryCount += 1
                }
            } else if !history.isComplete {
                ProgressView()
                    .controlSize(.small)
                Text("正在获取历史更新…")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    @MainActor
    private func loadHistory() async {
        let service = UpdateReleaseHistory.shared
        history = service.cachedSnapshot(current: currentVersion, latest: updateInfo.version)
        historyFailed = false
        do {
            while !history.isComplete {
                let snapshot = try await service.loadNextPage(current: currentVersion, latest: updateInfo.version)
                try Task.checkCancellation()
                history = snapshot
            }
        } catch {
            if !Task.isCancelled {
                historyFailed = true
            }
        }
    }
}

private struct UpdateDownloadCopyButton: View {
    @Environment(ToastPresenter.self) private var toast
    let downloadUrl: String

    var body: some View {
        Button {
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(downloadUrl, forType: .string)
            #else
            UIPasteboard.general.string = downloadUrl
            #endif
            toast.show(String(localized: "下载链接已复制"))
        } label: {
            Text("复制下载链接")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }
}

#Preview {
    UpdateAvailableSheet(
        updateInfo: AppUpdateInfo(
            version: "0.11.2",
            releaseName: "v0.11.2",
            releaseNotes: """
            ## 新功能
            - **深色模式** 适配完成
            - 新增 *收藏夹* 分组功能
            - `API` 请求速度优化

            ## 修复
            - 修复了启动时[崩溃](https://github.com)的问题
            - 优化了图片加载性能

            > 感谢所有用户的反馈

            ### 技术细节
            1. 升级了 Kingfisher 到 8.x
            2. 重构了缓存层

            ```swift
            let x = 42
            print(x)
            ```
            """,
            releaseUrl: "https://github.com/Eslzzyl/Pixiv-SwiftUI/releases",
            downloadUrl: "https://github.com/Eslzzyl/Pixiv-SwiftUI/releases/download/v0.17.0/Pixiv-SwiftUI.ipa"
        ),
        isPresented: .constant(true),
        onSkip: {}
    )
}
