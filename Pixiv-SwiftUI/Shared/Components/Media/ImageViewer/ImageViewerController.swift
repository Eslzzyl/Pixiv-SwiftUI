#if os(iOS)
import SwiftUI
import UIKit

final class ImageViewerController: UIViewController {
    var onPageChange: ((Int) -> Void)?
    var onReady: (() -> Void)?
    var onFinish: (() -> Void)?

    private let pages: [ViewerPage]
    private let sources: ViewerSources
    private let ugoiraStore: UgoiraStore?
    private var position: Int
    private let layout = UICollectionViewFlowLayout()
    private lazy var pager = ViewerPager(frame: .zero, collectionViewLayout: layout)
    private var counter: UIHostingController<ViewerCounter>?
    private var media: [ObjectIdentifier: ViewerMediaController] = [:]
    private var ratios: [Int: CGFloat] = [:]
    private var isShowingMenu = false
    private lazy var transition = ViewerTransition(
        source: { [weak self] in
            guard let self else { return nil }
            return sources.source(for: currentPage.index)
        },
        imageRect: { [weak self] in self?.currentImageRect ?? .zero },
        canDismiss: { [weak self] in self?.canDismiss == true }
    )

    init(pages: [ViewerPage], position: Int, sources: ViewerSources, ugoiraStore: UgoiraStore?) {
        self.pages = pages
        self.position = position
        self.sources = sources
        self.ugoiraStore = ugoiraStore
        super.init(nibName: nil, bundle: nil)
        transition.configure(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var prefersStatusBarHidden: Bool { true }
    private var currentPage: ViewerPage { pages[position] }
    private var currentCell: ViewerZoomCell? {
        pager.cellForItem(at: IndexPath(item: position, section: 0)) as? ViewerZoomCell
    }

    private var canDismiss: Bool {
        !isShowingMenu && presentedViewController == nil && !pager.isDragging && !pager.isDecelerating &&
            (currentCell?.allowsDismissal ?? true)
    }

    private func aspectRatio(for page: ViewerPage) -> CGFloat {
        let ratio = ratios[page.index] ?? sources.aspectRatio(for: page.index) ?? page.aspectRatio
        return ratio.isFinite && ratio > 0 ? ratio : 1
    }

    private var currentImageRect: CGRect {
        if let cell = currentCell, !cell.imageRect.isEmpty {
            return cell.convert(cell.imageRect, to: view)
        }
        let bounds = view.bounds
        let ratio = aspectRatio(for: currentPage)
        let width = min(bounds.width, bounds.height * ratio)
        let height = width / ratio
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        layout.sectionInsetReference = .fromContentInset
        pager.backgroundColor = .clear
        pager.contentInsetAdjustmentBehavior = .never
        pager.isPagingEnabled = true
        pager.showsHorizontalScrollIndicator = false
        pager.panGestureRecognizer.maximumNumberOfTouches = 1
        pager.isScrollEnabled = pages.count > 1
        pager.scrollsToTop = false
        pager.dataSource = self
        pager.delegate = self
        pager.register(ViewerZoomCell.self, forCellWithReuseIdentifier: "image")
        view.addSubview(pager)
        if pages.count > 1 { installCounter() }
    }

    private func installCounter() {
        let host = UIHostingController(rootView: ViewerCounter(position: position, count: pages.count))
        host.sizingOptions = .intrinsicContentSize
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12)
        ])
        host.didMove(toParent: self)
        counter = host
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let bounds = view.bounds
        guard !bounds.isEmpty, pager.frame != bounds else { return }
        UIView.performWithoutAnimation {
            layout.itemSize = bounds.size
            pager.frame = bounds
            pager.contentOffset = CGPoint(x: CGFloat(position) * bounds.width, y: 0)
            pager.layoutIfNeeded()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.layoutIfNeeded()
        sources.cover(currentPage.index)
        if let counter {
            counter.view.alpha = 0
            if transitionCoordinator?.animate(alongsideTransition: { _ in counter.view.alpha = 1 }) != true {
                counter.view.alpha = 1
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onReady?()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isBeingDismissed, let counter else { return }
        transitionCoordinator?.animate(alongsideTransition: { _ in
            counter.view.alpha = 0
        }, completion: { context in
            if context.isCancelled { counter.view.alpha = 1 }
        })
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        sources.cover(nil)
        onFinish?()
        onFinish = nil
    }

    override func accessibilityPerformEscape() -> Bool {
        guard presentedViewController == nil else { return false }
        dismiss(animated: true)
        return true
    }

    private func updatePaging() {
        let enabled = pages.count > 1 && (currentCell?.allowsDismissal ?? true)
        if pager.isScrollEnabled != enabled { pager.isScrollEnabled = enabled }
    }

    private func commitPage() {
        guard pager.bounds.width > 0 else { return }
        let target = Int((pager.contentOffset.x / pager.bounds.width).rounded())
        guard pages.indices.contains(target), target != position else { return }
        if let cell = currentCell {
            cell.resetZoom(animated: false)
            media[ObjectIdentifier(cell)]?.setCurrent(false)
        }
        position = target
        if let cell = currentCell { media[ObjectIdentifier(cell)]?.setCurrent(true) }
        updatePaging()
        counter?.rootView = ViewerCounter(position: target, count: pages.count)
        sources.cover(currentPage.index)
        onPageChange?(currentPage.index)
    }
}

extension ImageViewerController: UICollectionViewDataSource, UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        pages.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "image", for: indexPath)
        guard let cell = cell as? ViewerZoomCell else { preconditionFailure() }
        let page = pages[indexPath.item]
        let key = ObjectIdentifier(cell)
        let controller = ViewerMediaController(
            page: page,
            seed: sources.image(for: page.index),
            ugoiraStore: page.index == 0 ? ugoiraStore : nil,
            imageSink: ViewerImageSink(sources: sources, index: page.index, isFullscreen: true)
        ) { [weak self, weak cell] size in
            guard let self, let cell, size.width > 0, size.height > 0,
                  self.media[key]?.viewIfLoaded?.isDescendant(of: cell) == true else { return }
            let ratio = size.width / size.height
            self.ratios[page.index] = ratio
            cell.updateImageSize(size)
        }
        media[key] = controller
        controller.setCurrent(indexPath.item == position)
        addChild(controller)
        cell.install(controller.view, aspectRatio: aspectRatio(for: page))
        if let seed = sources.image(for: page.index) { cell.updateImageSize(seed.size) }
        controller.didMove(toParent: self)
        controller.view.addInteraction(UIContextMenuInteraction(delegate: self))
        cell.onInteractionChange = { [weak self, weak cell] in
            guard let self, let cell, cell === self.currentCell else { return }
            self.updatePaging()
        }
        cell.onSingleTap = { [weak self, weak cell] in
            guard let self, let cell, cell === self.currentCell, self.canDismiss else { return }
            self.dismiss(animated: true)
        }
        cell.onReuse = { [weak self] in
            guard let controller = self?.media.removeValue(forKey: key) else { return }
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        }
        return cell
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { commitPage() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        commitPage()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        commitPage()
    }
}

extension ImageViewerController: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard !pager.isDragging, !pager.isDecelerating else { return nil }
        let url = currentPage.imageURL
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            var actions = [UIAction(title: String(localized: "翻译图片"), image: UIImage(systemName: "text.bubble")) { [weak self] _ in
                self?.showTranslation(url: url, explain: false)
            }]
            if UserSettingStore.shared.userSetting.vlmEnabled {
                actions.append(UIAction(title: String(localized: "解释图片"), image: UIImage(systemName: "wand.and.stars")) { [weak self] _ in
                    self?.showTranslation(url: url, explain: true)
                })
            }
            return UIMenu(children: actions)
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        isShowingMenu = true
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        isShowingMenu = false
    }

    private func showTranslation(url: String, explain: Bool) {
        let store = ImageTranslationStore()
        let panel = ImageTranslationPanelView(store: store) { [weak self] in
            self?.presentedViewController?.dismiss(animated: true)
        }
        .environment(ThemeManager.shared)
        .environment(UserSettingStore.shared)
        .task {
            if explain {
                await store.explainImage(urlString: url)
            } else {
                await store.translateImage(urlString: url)
            }
        }
        let host = UIHostingController(rootView: panel)
        host.sheetPresentationController?.detents = [.medium(), .large()]
        host.sheetPresentationController?.prefersGrabberVisible = true
        present(host, animated: true)
    }
}

private final class ViewerPager: UICollectionView {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer {
            let velocity = panGestureRecognizer.velocity(in: self)
            guard abs(velocity.x) > abs(velocity.y) else { return false }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

private struct ViewerCounter: View {
    let position: Int
    let count: Int

    var body: some View {
        Text("\(position + 1) / \(count)")
            .font(.subheadline.weight(.medium).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background {
                if #available(iOS 26.0, *) {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(.clear)
                        .glassEffect(.regular, in: .rect(cornerRadius: 12))
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(.ultraThinMaterial)
                }
            }
            .environment(\.colorScheme, .dark)
    }
}

#Preview("Viewer Counter") {
    ViewerCounter(position: 2, count: 10)
}
#endif
