#if os(iOS)
import SwiftUI
import UIKit

struct IllustPagesPresenter: UIViewControllerRepresentable {
    @Environment(UserSettingStore.self) private var userSettingStore
    let illust: Illusts
    @Binding var currentPage: Int
    @Binding var isPresented: Bool
    let detailSources: ViewerSources

    func makeUIViewController(context: Context) -> Presenter {
        Presenter()
    }

    func updateUIViewController(_ presenter: Presenter, context: Context) {
        presenter.configure(self)
    }

    static func dismantleUIViewController(_ presenter: Presenter, coordinator: ()) {
        presenter.tearDown()
    }

    final class Presenter: UIViewController {
        private var configuration: IllustPagesPresenter?
        private weak var browser: IllustPagesNavigationController?
        private var scheduled = false

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            showIfNeeded()
        }

        func configure(_ configuration: IllustPagesPresenter) {
            self.configuration = configuration
            guard browser == nil, !scheduled else { return }
            scheduled = true
            Task { @MainActor [weak self] in
                self?.scheduled = false
                self?.showIfNeeded()
            }
        }

        private func showIfNeeded() {
            guard let configuration, configuration.isPresented, browser == nil,
                  let window = viewIfLoaded?.window, presentedViewController == nil else { return }
            let settings = configuration.userSettingStore.userSetting
            let illust = configuration.illust
            let sources = configuration.detailSources
            let pages = IllustPageDescriptor.pages(
                for: illust,
                previewQuality: settings.feedPreviewQuality,
                fullscreenQuality: illust.type == "manga" ? settings.mangaQuality : settings.zoomQuality,
                knownRatio: sources.aspectRatio(for:)
            )
            let index = configuration.currentPage
            let columns: (CGFloat) -> Int = { width in
                ResponsiveGrid.columnCount(for: max(0, width - 2 * IllustPagesGeometry.spacing), userSetting: settings)
            }
            let select: (Int) -> Void = { [weak self] page in
                guard let configuration = self?.configuration, configuration.currentPage != page else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { configuration.currentPage = page }
            }
            let grid = IllustPagesController(
                pages: pages,
                currentPage: index,
                columns: columns(window.safeAreaLayoutGuide.layoutFrame.width),
                prefetchCount: settings.listMultiPagePrefetchCount,
                onPageChange: select
            )
            grid.columnCountForWidth = columns
            if let image = sources.image(for: index) {
                grid.sources.record(image, for: index)
            }
            let navigation = IllustPagesNavigationController(grid: grid, detailSources: sources, isEmpty: pages.isEmpty)
            navigation.onClose = { [weak self] in
                self?.configuration?.isPresented = false
            }
            browser = navigation
            present(navigation, animated: true)
        }

        func tearDown() {
            configuration = nil
            guard let browser, !browser.isBeingDismissed else { return }
            browser.onClose = nil
            dismiss(animated: false)
        }
    }
}
#endif
