import SwiftUI
import Kingfisher
#if os(macOS)
import AppKit

@MainActor
final class ImageViewerWindowManager: NSObject, NSWindowDelegate {
    static let shared = ImageViewerWindowManager()
    private static let imageViewerWindowIdentifier = NSUserInterfaceItemIdentifier("com.pixiv.app.image-viewer-window")

    private var window: NSWindow?

    private override init() {
        super.init()
    }

    func showSingleImage(illust: Illusts, url: String, title: String, aspectRatio: CGFloat) {
        showMultiImages(illust: illust, urls: [url], initialPage: 0, title: title, aspectRatios: [aspectRatio])
    }

    func showMultiImages(
        illust: Illusts? = nil,
        urls: [String],
        initialPage: Int,
        title: String,
        aspectRatios: [CGFloat],
        fallbackURLs: [[String]] = []
    ) {
        guard !urls.isEmpty else { return }

        if let existingWindow = window {
            updateWindowContent(
                window: existingWindow,
                illust: illust,
                urls: urls,
                initialPage: initialPage,
                title: title,
                aspectRatios: aspectRatios,
                fallbackURLs: fallbackURLs
            )
            existingWindow.makeKeyAndOrderFront(nil)
            return
        }

        let contentView = ImageViewerWindowContent(
            illust: illust,
            imageURLs: urls,
            aspectRatios: aspectRatios,
            initialPage: initialPage,
            title: title,
            fallbackURLs: fallbackURLs,
            onClose: { [weak self] in
                self?.close()
            }
        )
        .frame(minWidth: 400, minHeight: 300)

        let hostingController = makeHostingController(rootView: contentView)

        let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let screen = NSApplication.shared.keyWindow?.screen ?? NSScreen.main
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: styleMask,
                              backing: .buffered,
                              defer: true,
                              screen: screen)
        window.toolbarStyle = .unified

        window.contentViewController = hostingController
        window.delegate = self
        window.identifier = Self.imageViewerWindowIdentifier
        window.title = title
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 400, height: 300)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.backgroundColor = .windowBackgroundColor

        window.standardWindowButton(.documentIconButton)?.isHidden = true
        window.standardWindowButton(.documentVersionsButton)?.isHidden = true

        adjustWindowSize(window: window, aspectRatios: aspectRatios, initialPage: initialPage)

        DispatchQueue.main.async {
            window.center()
            window.makeKeyAndOrderFront(nil)
        }

        self.window = window
    }

    func showUgoira(illust: Illusts, store: UgoiraStore) {
        if let existingWindow = window {
            updateWindowForUgoira(window: existingWindow, illust: illust, store: store)
            existingWindow.makeKeyAndOrderFront(nil)
            return
        }

        let contentView = UgoiraWindowContent(
            illust: illust,
            store: store,
            onClose: { [weak self] in
                self?.close()
            }
        )
        .frame(minWidth: 400, minHeight: 300)

        let hostingController = makeHostingController(rootView: contentView)

        let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let screen = NSApplication.shared.keyWindow?.screen ?? NSScreen.main
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: styleMask,
                              backing: .buffered,
                              defer: true,
                              screen: screen)
        window.toolbarStyle = .unified

        window.contentViewController = hostingController
        window.delegate = self
        window.identifier = UgoiraWindowContent.windowIdentifier
        window.title = illust.title
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 400, height: 300)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.backgroundColor = .windowBackgroundColor

        window.standardWindowButton(.documentIconButton)?.isHidden = true
        window.standardWindowButton(.documentVersionsButton)?.isHidden = true

        let aspectRatio = illust.safeAspectRatio
        adjustWindowSize(window: window, aspectRatios: [aspectRatio], initialPage: 0)

        DispatchQueue.main.async {
            window.center()
            window.makeKeyAndOrderFront(nil)
        }

        self.window = window
    }

    func close() {
        guard let window else { return }
        self.window = nil
        window.contentViewController = nil
        window.delegate = nil
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow,
              closingWindow === window else {
            return
        }

        window = nil
        closingWindow.contentViewController = nil
        closingWindow.delegate = nil
    }

    private func updateWindowContent(
        window: NSWindow,
        illust: Illusts?,
        urls: [String],
        initialPage: Int,
        title: String,
        aspectRatios: [CGFloat],
        fallbackURLs: [[String]]
    ) {
        let contentView = ImageViewerWindowContent(
            illust: illust,
            imageURLs: urls,
            aspectRatios: aspectRatios,
            initialPage: initialPage,
            title: title,
            fallbackURLs: fallbackURLs,
            onClose: { [weak self] in
                self?.close()
            }
        )
        .frame(minWidth: 400, minHeight: 300)

        let hostingController = makeHostingController(rootView: contentView)
        replaceContent(
            of: window,
            with: hostingController,
            title: title,
            identifier: Self.imageViewerWindowIdentifier
        )

        adjustWindowSize(window: window, aspectRatios: aspectRatios, initialPage: initialPage)
    }

    private func updateWindowForUgoira(window: NSWindow, illust: Illusts, store: UgoiraStore) {
        let contentView = UgoiraWindowContent(
            illust: illust,
            store: store,
            onClose: { [weak self] in
                self?.close()
            }
        )
        .frame(minWidth: 400, minHeight: 300)

        let hostingController = makeHostingController(rootView: contentView)
        replaceContent(
            of: window,
            with: hostingController,
            title: illust.title,
            identifier: UgoiraWindowContent.windowIdentifier
        )

        let aspectRatio = illust.safeAspectRatio
        adjustWindowSize(window: window, aspectRatios: [aspectRatio], initialPage: 0)
    }

    private func makeHostingController<Content: View>(
        rootView: Content
    ) -> NSHostingController<some View> {
        let hostingController = NSHostingController(
            rootView: rootView
                .environment(ThemeManager.shared)
                .environment(UserSettingStore.shared)
        )
        hostingController.sceneBridgingOptions = [.toolbars]
        return hostingController
    }

    private func replaceContent<Content: View>(
        of window: NSWindow,
        with hostingController: NSHostingController<Content>,
        title: String,
        identifier: NSUserInterfaceItemIdentifier
    ) {
        window.contentViewController = nil
        window.contentViewController = hostingController
        window.delegate = self
        window.identifier = identifier
        window.title = title
    }

    private func adjustWindowSize(window: NSWindow, aspectRatios: [CGFloat], initialPage: Int) {
        guard let screen = window.screen ?? NSScreen.main else { return }

        let screenFrame = screen.visibleFrame
        let screenWidth = screenFrame.width
        let screenHeight = screenFrame.height

        let maxWindowWidth = screenWidth * 0.9
        let maxWindowHeight = screenHeight * 0.9

        let aspectRatio = initialPage < aspectRatios.count ? aspectRatios[initialPage] : 1.0

        var windowSize: NSSize

        let maxAspectRatio = maxWindowWidth / maxWindowHeight

        if aspectRatio >= maxAspectRatio {
            windowSize = NSSize(width: maxWindowWidth, height: maxWindowWidth / aspectRatio)
        } else {
            windowSize = NSSize(width: maxWindowHeight * aspectRatio, height: maxWindowHeight)
        }

        windowSize.width = max(windowSize.width, 400)
        windowSize.height = max(windowSize.height, 300)

        let newFrame = NSRect(
            x: screenFrame.midX - windowSize.width / 2,
            y: screenFrame.midY - windowSize.height / 2,
            width: windowSize.width,
            height: windowSize.height
        )

        window.setFrame(newFrame, display: false, animate: false)
    }
}

#endif
