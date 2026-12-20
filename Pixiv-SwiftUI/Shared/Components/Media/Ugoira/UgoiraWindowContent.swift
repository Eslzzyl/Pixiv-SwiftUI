import SwiftUI
import Kingfisher
import os.log
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif

#if os(macOS)

struct UgoiraWindowContent: View {
    static let windowIdentifier = NSUserInterfaceItemIdentifier("com.pixiv.app.ugoira-window")

    let illust: Illusts
    var store: UgoiraStore
    let onClose: () -> Void

    @State private var isPlaying = true
    @State private var showExportPanel = false
    @State private var keyboardMonitor: Any?
    @State private var isWindowVisible = true

    private var aspectRatio: CGFloat {
        illust.safeAspectRatio
    }

    var body: some View {
        ZStack {
            if store.isReady {
                UgoiraView(
                    frameURLs: store.frameURLs,
                    frameDelays: store.frameDelays,
                    aspectRatio: aspectRatio,
                    expiration: store.expiration,
                    isPlaying: isPlaying && isWindowVisible,
                    onDecodeFailure: {
                        store.recoverFromDecodeFailure()
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Group {
                    if case .downloading(let receivedBytes, let totalBytes) = store.status {
                        VStack {
                            Spacer()
                            UgoiraLoadingStatusCard(
                                state: .downloading(receivedBytes: receivedBytes, totalBytes: totalBytes),
                                onCancel: { store.cancelDownload() }
                            )
                            .padding(.horizontal, 20)
                            .padding(.bottom, 78)
                        }
                    } else if case .unzipping = store.status {
                        VStack {
                            Spacer()
                            UgoiraLoadingStatusCard(state: .unzipping)
                                .padding(.horizontal, 20)
                                .padding(.bottom, 78)
                        }
                    } else if case .error(let message) = store.status {
                        VStack(spacing: 16) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 48))
                                .foregroundColor(.orange)
                            Text(message)
                                .multilineTextAlignment(.center)
                            Button("重试") {
                                store.startDownload()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    } else {
                        Button("播放") { store.startDownload() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }

            UgoiraBottomStatusBar(
                illust: illust,
                isPlaying: $isPlaying
            )
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Spacer()
                Menu {
                    Button(action: { showExportPanel = true }) {
                        Label("导出 GIF", systemImage: "square.and.arrow.up")
                    }
                    .disabled(!store.isReady)

                    Button(action: { isPlaying.toggle() }) {
                        Label(
                            isPlaying ? "暂停" : "播放",
                            systemImage: isPlaying ? "pause.fill" : "play.fill"
                        )
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                }
                .menuIndicator(.hidden)
                .menuStyle(.borderlessButton)
                .accessibilityLabel(String(localized: "更多"))
            }
        }
        .ignoresSafeArea()
        .onAppear {
            setupKeyboardShortcuts()
            if !store.isReady {
                store.startDownload()
            }
        }
        .onDisappear {
            removeKeyboardShortcuts()
            isPlaying = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { notification in
            handleVisibilityChange(notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { notification in
            handleVisibilityChange(notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { notification in
            handleVisibilityChange(notification)
        }
        .sheet(isPresented: $showExportPanel) {
            ExportPanel(illust: illust, store: store, isPresented: $showExportPanel)
        }
        .frame(minWidth: 800, minHeight: 600)
    }

    private func setupKeyboardShortcuts() {
        guard keyboardMonitor == nil else { return }

        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let window = event.window,
                  window == NSApp.keyWindow,
                  window.identifier == Self.windowIdentifier else {
                return event
            }

            switch event.keyCode {
            case 49: // Space
                isPlaying.toggle()
                return nil
            case 53: // Escape
                isPlaying = false
                onClose()
                return nil
            case 13: // W
                if event.modifierFlags.contains(.command) {
                    isPlaying = false
                    onClose()
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    private func removeKeyboardShortcuts() {
        if let keyboardMonitor {
            NSEvent.removeMonitor(keyboardMonitor)
            self.keyboardMonitor = nil
        }
    }

    private func handleVisibilityChange(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window.identifier == Self.windowIdentifier else {
            return
        }

        isWindowVisible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }
}

struct UgoiraMetadataTag: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background {
                if #available(iOS 26.0, macOS 26.0, *) {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.clear)
                        .glassEffect(.regular, in: .rect(cornerRadius: 8))
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.ultraThinMaterial)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.primary.opacity(0.1), lineWidth: 0.5)
            )
    }
}

struct UgoiraBottomStatusBar: View {
    let illust: Illusts
    @Binding var isPlaying: Bool

    var body: some View {
        VStack {
            Spacer()

            HStack(spacing: 8) {
                Button(action: { isPlaying.toggle() }) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                }
                .adaptiveCircularGlassButtonStyle()
                .accessibilityLabel(isPlaying ? String(localized: "暂停") : String(localized: "播放"))

                UgoiraMetadataTag(text: "PID \(illust.id)")
                UgoiraMetadataTag(text: "\(illust.width)x\(illust.height)")
                UgoiraMetadataTag(text: "GIF")

                if isPlaying {
                    UgoiraMetadataTag(text: "正在播放")
                } else {
                    UgoiraMetadataTag(text: "已暂停")
                }

                Spacer()
            }
            .padding(16)
        }
    }
}

struct ExportPanel: View {
    let illust: Illusts
    var store: UgoiraStore
    @Binding var isPresented: Bool

    @State private var isExporting = false
    @State private var exportError: String?
    @State private var exportTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 20) {
            Text("导出 GIF")
                .font(.title2)
                .fontWeight(.semibold)

            if isExporting {
                VStack(spacing: 12) {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .frame(width: 200)

                    Text("正在导出...")
                        .foregroundColor(.secondary)

                    Button("取消") {
                        exportTask?.cancel()
                    }
                    .buttonStyle(.bordered)
                }
            } else if let exportError {
                Text(exportError)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)

                HStack(spacing: 12) {
                    Button("取消") {
                        isPresented = false
                    }
                    .buttonStyle(.bordered)

                    Button("重试") {
                        exportGIF()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                Text("将动图导出为 GIF 格式")
                    .foregroundColor(.secondary)

                HStack(spacing: 12) {
                    Button("取消") {
                        isPresented = false
                    }
                    .buttonStyle(.bordered)

                    Button("导出") {
                        exportGIF()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(30)
        .frame(width: 300)
        .onDisappear {
            exportTask?.cancel()
        }
    }

    private func exportGIF() {
        guard store.isReady, !store.frameURLs.isEmpty else {
            exportError = GIFExportError.noFrames.localizedDescription
            return
        }

        exportError = nil
        isExporting = true

        let frameURLs = store.frameURLs
        let frameDelays = store.frameDelays
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(store.illustId)_ugoira-\(UUID().uuidString).gif")

        UgoiraResourceLoader.shared.beginExport()
        exportTask = Task {
            defer { try? FileManager.default.removeItem(at: outputURL) }
            do {
                do {
                    defer { UgoiraResourceLoader.shared.endExport() }
                    try await GIFExporter.export(
                        frameURLs: frameURLs,
                        delays: frameDelays,
                        outputURL: outputURL
                    )
                }
                try Task.checkCancellation()

                try await showSavePanel(url: outputURL)
                isExporting = false
                isPresented = false
            } catch is CancellationError {
                isExporting = false
            } catch {
                isExporting = false
                exportError = error.localizedDescription
                AppLog.ugoira.error("Export failed: \(error)")
            }
            exportTask = nil
        }
    }

    @MainActor
    private func showSavePanel(url: URL) async throws {
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [UTType.gif]

        let safeTitle = ImageSaver.sanitizeFilename(illust.title)
        let safeAuthor = ImageSaver.sanitizeFilename(illust.user.name)
        let filename = "\(safeAuthor)_\(safeTitle).gif"
        savePanel.nameFieldStringValue = filename

        guard await savePanel.begin() == .OK, let saveURL = savePanel.url else { throw CancellationError() }
        try await Self.saveExport(from: url, to: saveURL)
    }

    @concurrent
    private static func saveExport(from source: URL, to destination: URL) async throws {
        try Task.checkCancellation()
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        try Task.checkCancellation()
        try data.write(to: destination, options: .atomic)
    }
}

#Preview("Ugoira Viewer") {
    UgoiraWindowContent(
        illust: Illusts(
            id: 123,
            title: "测试动图",
            type: "ugoira",
            imageUrls: ImageUrls(
                squareMedium: "",
                medium: "",
                large: ""
            ),
            caption: "",
            restrict: 0,
            user: User(
                profileImageUrls: ProfileImageUrls(px16x16: "", px50x50: "", px170x170: ""),
                id: .string("1"),
                name: "测试用户",
                account: "test"
            ),
            tags: [],
            tools: [],
            createDate: "2024-01-01",
            pageCount: 1,
            width: 800,
            height: 600,
            sanityLevel: 0,
            xRestrict: 0,
            metaSinglePage: nil,
            metaPages: [],
            totalView: 0,
            totalBookmarks: 0,
            isBookmarked: false,
            bookmarkRestrict: nil,
            visible: true,
            isMuted: false,
            illustAIType: 0
        ),
        store: UgoiraStore(illustId: 123),
        onClose: {}
    )
    .frame(width: 800, height: 600)
}

#endif
