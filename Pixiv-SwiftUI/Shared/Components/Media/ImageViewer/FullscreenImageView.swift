#if os(iOS)
import SwiftUI
import UIKit

struct FullscreenImageView: UIViewControllerRepresentable {
    let pages: () -> [ViewerPage]
    @Binding var currentPage: Int
    @Binding var isPresented: Bool
    let sources: ViewerSources
    var ugoiraStore: UgoiraStore?

    func makeUIViewController(context: Context) -> Presenter {
        Presenter()
    }

    func updateUIViewController(_ presenter: Presenter, context: Context) {
        presenter.update(self)
    }

    static func dismantleUIViewController(_ presenter: Presenter, coordinator: ()) {
        presenter.tearDown()
    }

    final class Presenter: UIViewController {
        private var configuration: FullscreenImageView?
        private weak var viewer: ImageViewerController?
        private var pendingPresentation: Task<Void, Never>?

        override func loadView() {
            let host = UIView()
            host.isUserInteractionEnabled = false
            view = host
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            presentIfNeeded()
        }

        func update(_ configuration: FullscreenImageView) {
            self.configuration = configuration
            if !configuration.isPresented {
                if let viewer, !viewer.isBeingDismissed { viewer.dismiss(animated: true) }
                return
            }
            guard viewer == nil, pendingPresentation == nil else { return }
            pendingPresentation = Task { [weak self] in
                self?.pendingPresentation = nil
                self?.presentIfNeeded()
            }
        }

        private func presentIfNeeded() {
            guard let configuration, configuration.isPresented, viewer == nil,
                  viewIfLoaded?.window != nil else { return }
            let pages = configuration.pages()
            guard let position = pages.firstIndex(where: { $0.index == configuration.currentPage }),
                  presentedViewController == nil else {
                configuration.isPresented = false
                return
            }
            let controller = ImageViewerController(
                pages: pages,
                position: position,
                sources: configuration.sources,
                ugoiraStore: configuration.ugoiraStore
            )
            controller.onPageChange = { [weak self] index in
                guard let configuration = self?.configuration, configuration.currentPage != index else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { configuration.currentPage = index }
            }
            controller.onFinish = { [weak self, weak controller] in
                guard let self, let controller, viewer === controller else { return }
                viewer = nil
                self.configuration?.isPresented = false
            }
            viewer = controller
            present(controller, animated: true)
        }

        func tearDown() {
            pendingPresentation?.cancel()
            configuration = nil
            if let viewer, !viewer.isBeingDismissed {
                viewer.dismiss(animated: false)
            }
        }
    }
}

#Preview("Fullscreen Pager") {
    @Previewable @State var sources = ViewerSources()
    @Previewable @State var showing = false
    @Previewable @State var page = 0
    Button {
        showing = true
    } label: {
        Image(systemName: "photo")
            .resizable()
            .scaledToFit()
            .viewerSource(sources, index: 0)
    }
    .onAppear {
        if let image = UIImage(systemName: "photo") { sources.record(image, for: 0) }
    }
    .background {
        FullscreenImageView(
            pages: { [ViewerPage(index: 0, imageURL: "", fallbackURLs: [], aspectRatio: 1.25)] },
            currentPage: $page,
            isPresented: $showing,
            sources: sources
        )
    }
}
#endif
