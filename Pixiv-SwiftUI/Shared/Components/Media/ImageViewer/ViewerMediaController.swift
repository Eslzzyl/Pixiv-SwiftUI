#if os(iOS)
import Observation
import SwiftUI
import UIKit

@MainActor
final class ViewerMediaController: UIViewController {
    private let onSize: (CGSize) -> Void
    private let model: ViewerMediaControllerModel
    private let imageSink: ViewerImageSink

    init(
        page: ViewerPage,
        seed: UIImage?,
        ugoiraStore: UgoiraStore?,
        imageSink: ViewerImageSink,
        onSize: @escaping (CGSize) -> Void
    ) {
        self.onSize = onSize
        self.imageSink = imageSink
        self.model = ViewerMediaControllerModel(
            page: page,
            seed: seed,
            ugoiraStore: ugoiraStore
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.clipsToBounds = true
        let content = ViewerMediaContent(model: model, onSize: onSize)
            .environment(\.viewerImageSink, imageSink)
            .environment(ThemeManager.shared)
            .environment(UserSettingStore.shared)
        let controller = UIHostingController(rootView: content)
        controller.safeAreaRegions = []
        addChild(controller)
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        controller.didMove(toParent: self)
    }

    func setCurrent(_ current: Bool) {
        model.isCurrent = current
    }
}

@MainActor
@Observable
private final class ViewerMediaControllerModel {
    let page: ViewerPage
    let seed: UIImage?
    let ugoiraStore: UgoiraStore?
    var isCurrent = false
    var aspectRatio: CGFloat

    init(page: ViewerPage, seed: UIImage?, ugoiraStore: UgoiraStore?) {
        self.page = page
        self.seed = seed
        if let size = seed?.size, size.height > 0 {
            aspectRatio = size.width / size.height
        } else {
            aspectRatio = page.aspectRatio
        }
        self.ugoiraStore = ugoiraStore
    }
}

private struct ViewerMediaContent: View {
    let model: ViewerMediaControllerModel
    let onSize: (CGSize) -> Void

    var body: some View {
        Group {
            if model.page.index == 0,
               let store = model.ugoiraStore,
               store.isReady {
                UgoiraView(
                    frameURLs: store.frameURLs,
                    frameDelays: store.frameDelays,
                    aspectRatio: model.aspectRatio,
                    expiration: store.expiration,
                    thumbnailURL: model.page.imageURL,
                    isPlaying: model.isCurrent,
                    seedImage: model.seed,
                    fallbackURLs: model.page.fallbackURLs,
                    onDecodeFailure: { store.recoverFromDecodeFailure() },
                    onSizeChange: updateSize
                )
            } else {
                ProgressiveCachedAsyncImage(
                    targetURL: model.page.imageURL,
                    fallbackURLs: model.page.fallbackURLs,
                    aspectRatio: model.aspectRatio,
                    contentMode: .fit,
                    priority: model.isCurrent ? ImageRequestPriority.visible : ImageRequestPriority.prefetch,
                    showsProgressRing: model.isCurrent,
                    seedImage: model.seed,
                    onSizeChange: updateSize
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func updateSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        model.aspectRatio = size.width / size.height
        onSize(size)
    }
}

#Preview {
    ViewerMediaContent(model: ViewerMediaControllerModel(
        page: ViewerPage(index: 0, imageURL: "", fallbackURLs: [], aspectRatio: 1),
        seed: UIImage(systemName: "photo"),
        ugoiraStore: nil
    ), onSize: { _ in })
    .environment(ThemeManager.shared)
    .environment(UserSettingStore.shared)
}
#endif
