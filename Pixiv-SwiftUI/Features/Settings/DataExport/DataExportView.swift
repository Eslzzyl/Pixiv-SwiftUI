import SwiftUI
import UniformTypeIdentifiers
import os.log

#if os(macOS)
import AppKit
#endif

struct DataExportView: View {
    @State private var viewModel = DataExportViewModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                ForEach(ExportItemType.allCases) { itemType in
                    ExportItemRow(
                        itemType: itemType,
                        isExporting: viewModel.isExporting,
                        isSharing: viewModel.showShareSheet,
                        onExport: { privacy in
                            Task {
                                await viewModel.export(itemType, privacy: privacy)
                            }
                        },
                        onImport: { url in
                            viewModel.prepareImport(itemType: itemType, url: url)
                        }
                    )
                }

                if let issues = URL(string: "https://github.com/Eslzzyl/Pixiv-SwiftUI/issues") {
                    Link("在 GitHub 反馈问题", destination: issues)
                }

                if let stats = viewModel.logStats {
                    Text(logSummary(stats))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Divider()

                Text("兼容 PixEz Flutter 导出的数据格式")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding()
        }
        .navigationTitle("数据导入/导出")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .alert("错误", isPresented: $viewModel.showError) {
            Button("确定", role: .cancel) {
                viewModel.dismissError()
            }
        } message: {
            Text(viewModel.errorMessage)
        }
        .overlay {
            if viewModel.showConflictDialog, let itemType = viewModel.conflictItemType {
                ConflictDialog(itemType: itemType) { strategy in
                    Task {
                        await viewModel.handleImport(strategy: strategy)
                    }
                }
                .background(.black.opacity(0.3))
            }
        }
        #if os(iOS)
        .sheet(isPresented: $viewModel.showShareSheet, onDismiss: viewModel.finishExport) {
            if let url = viewModel.shareURL {
                ShareSheetView(items: [url])
            }
        }
        #endif
        .onChange(of: viewModel.showShareSheet) { _, isShowing in
            #if os(macOS)
            if isShowing, let url = viewModel.shareURL {
                showSavePanel(for: url)
            }
            #endif
        }
        .onChange(of: viewModel.showToast) { _, show in
            if show {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    withAnimation {
                        viewModel.showToast = false
                    }
                }
            }
        }
        .task {
            viewModel.refreshLogStatistics()
        }
    }

    private func logSummary(_ stats: LogStatistics) -> String {
        let size = ByteCountFormatter.string(fromByteCount: stats.totalBytes, countStyle: .file)
        let exitState = stats.previousSessionUnclean
            ? String(localized: "异常退出")
            : String(localized: "正常退出")
        return String(localized: "日志文件：\(stats.fileCount) 个，共 \(size) · 上次退出：\(exitState)")
    }

    #if os(macOS)
    private func showSavePanel(for url: URL) {
        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        savePanel.nameFieldStringValue = url.lastPathComponent
        savePanel.allowedContentTypes = [UTType(filenameExtension: url.pathExtension) ?? .data]
        savePanel.isExtensionHidden = false

        savePanel.begin { response in
            if response == .OK, let saveURL = savePanel.url {
                do {
                    let fileData = try Data(contentsOf: url)
                    try fileData.write(to: saveURL)
                } catch {
                    AppLog.general.error("Failed to save file: \(error)")
                }
            }
            viewModel.finishExport()
        }
    }
    #endif
}

struct ShareSheetView: View {
    let items: [Any]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if os(iOS)
        ShareActivityView(activityItems: items) {
            dismiss()
        }
        #endif
    }
}

#if os(iOS)
import UIKit

struct ShareActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]
    let onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            onComplete()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

struct ExportItemRow: View {
    let itemType: ExportItemType
    let isExporting: Bool
    let isSharing: Bool
    let onExport: (DiagnosticsPrivacy) -> Void
    let onImport: (URL) -> Void

    @State private var showFilePicker = false
    @State private var privacy = DiagnosticsPrivacy.publicIssue

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: itemType.icon)
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 40, height: 40)
                    .background(Color.accentColor.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 4) {
                    Text(itemType.displayName)
                        .font(.headline)

                    Text(description(for: itemType))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            if itemType == .diagnostics {
                Picker("脱敏程度", selection: $privacy) {
                    Text("公开反馈").tag(DiagnosticsPrivacy.publicIssue)
                    Text("详细排查").tag(DiagnosticsPrivacy.detailed)
                }
                .pickerStyle(.segmented)
                .disabled(isExporting)
                .onChange(of: isSharing) { _, sharing in
                    if !sharing { privacy = .publicIssue }
                }

                Group {
                    if privacy == .publicIssue {
                        Text("适合提交 GitHub Issue。保留设备环境、日志模板和崩溃调用栈，隐藏动态内容和旧日志正文。")
                    } else {
                        Text("详细日志会过滤登录凭据，仍可能包含账号、作品、搜索词和本地路径。请勿公开上传。")
                            .foregroundStyle(.orange)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                Button {
                    onExport(privacy)
                } label: {
                    HStack {
                        if isExporting {
                            ProgressView()
                                .scaleEffect(0.8)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                        }
                        if itemType == .diagnostics && privacy == .detailed {
                            Text("导出详细日志")
                        } else {
                            Text("导出")
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isExporting)

                if itemType.supportsImport {
                    Button {
                        showFilePicker = true
                    } label: {
                        HStack {
                            Image(systemName: "square.and.arrow.down")
                            Text("导入")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding()
        .background(rowBackgroundColor)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    onImport(url)
                }
            case .failure:
                break
            }
        }
    }

    private func description(for type: ExportItemType) -> String {
        switch type {
        case .searchHistory:
            return "导出/导入搜索历史记录"
        case .glanceHistory:
            return "导出/导入插画和小说浏览历史"
        case .muteData:
            return "导出/导入屏蔽的标签、用户和作品"
        case .diagnostics:
            return String(localized: "导出运行日志、设备环境和错误摘要（zip）")
        }
    }

    private var rowBackgroundColor: Color {
        #if os(iOS)
        Color(.secondarySystemBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }
}

#Preview {
    NavigationStack {
        DataExportView()
    }
}
