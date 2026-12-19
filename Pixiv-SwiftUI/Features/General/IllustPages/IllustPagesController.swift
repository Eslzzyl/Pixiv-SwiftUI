#if os(iOS)
import UIKit

@MainActor
final class IllustPagesController: UIViewController {
    let sources = ViewerSources()
    private(set) var selectedPage: Int
    var columnCountForWidth: ((CGFloat) -> Int)?

    private let pages: [IllustPageDescriptor]
    private let positions: [Int: Int]
    private let prefetchCount: Int
    private let onPageChange: (Int) -> Void
    private let waterfallLayout = IllustPagesWaterfallLayout()
    private lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: waterfallLayout)
    private var hiddenCard: Int?
    private var transitioning = false
    private var interactionFrozen = false
    private var pendingRatios: [Int: CGFloat] = [:]
    private var ratioUpdateScheduled = false
    private var lastSafeWidth: CGFloat = -1

    private struct PrefetchKey: Equatable {
        let first: Int
        let last: Int
        let forward: Bool
    }
    private var lastPrefetchKey: PrefetchKey?
    private var lastPrefetchOffset: CGFloat?
    private var pendingReadingAnchor: ReadingAnchor?
    private var viewer: ImageViewerController?

    private struct ReadingAnchor {
        let index: Int
        let offset: CGFloat
    }

    init(
        pages: [IllustPageDescriptor],
        currentPage: Int,
        columns: Int,
        prefetchCount: Int,
        onPageChange: @escaping (Int) -> Void
    ) {
        self.pages = pages
        positions = Dictionary(uniqueKeysWithValues: pages.enumerated().map { ($0.element.index, $0.offset) })
        selectedPage = positions[currentPage] == nil ? pages.first?.index ?? currentPage : currentPage
        self.prefetchCount = prefetchCount
        self.onPageChange = onPageChange
        waterfallLayout.columns = max(columns, 1)
        super.init(nibName: nil, bundle: nil)
        sources.prepareSource = { [weak self] index in
            guard let self, let viewer = self.viewer, !viewer.isBeingPresented else { return }
            self.flushRatios()
            self.reveal(index, animated: false)
            self.setTransitioning(true)
        }
        sources.onCoverChange = { [weak self] index in
            guard let self else { return }
            if let previous = self.hiddenCard { self.setCardHidden(false, index: previous) }
            if let index { self.setCardHidden(true, index: index) }
            if index == nil { self.setTransitioning(false) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.showsVerticalScrollIndicator = true
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(IllustPageCell.self, forCellWithReuseIdentifier: "illust-page")
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        ])
        if pages.isEmpty {
            var configuration = UIContentUnavailableConfiguration.empty()
            configuration.text = String(localized: "没有可浏览的页面")
            configuration.image = UIImage(systemName: "photo.on.rectangle.angled")
            contentUnavailableConfiguration = configuration
        }
        waterfallLayout.configure(pages)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        collectionView.layoutIfNeeded()
        if let pendingReadingAnchor {
            restore(pendingReadingAnchor)
            self.pendingReadingAnchor = nil
        } else {
            reveal(selectedPage, animated: false)
        }
        prefetchAroundVisible()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let rawSafeWidth = max(view.bounds.width - view.safeAreaInsets.left - view.safeAreaInsets.right, 0)
        if rawSafeWidth != lastSafeWidth {
            lastSafeWidth = rawSafeWidth
            if let columnCountForWidth {
                let anchor = readingAnchor()
                let columns = max(columnCountForWidth(rawSafeWidth), 1)
                if waterfallLayout.columns != columns {
                    waterfallLayout.columns = columns
                    collectionView.layoutIfNeeded()
                    if let anchor { restore(anchor) }
                }
            }
        }
        if let pendingReadingAnchor, !collectionView.bounds.isEmpty {
            collectionView.layoutIfNeeded()
            restore(pendingReadingAnchor)
            self.pendingReadingAnchor = nil
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        pendingReadingAnchor = readingAnchor()
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.collectionView.layoutIfNeeded()
            if let pendingReadingAnchor = self.pendingReadingAnchor {
                self.restore(pendingReadingAnchor)
                self.pendingReadingAnchor = nil
            }
        }
    }

    func reveal(_ index: Int, animated: Bool, center: Bool = false) {
        guard let item = positions[index], isViewLoaded, !collectionView.bounds.isEmpty else { return }
        collectionView.layoutIfNeeded()
        let geometry = waterfallLayout.geometry
        guard geometry.frames.indices.contains(item) else { return }
        let target = geometry.offset(for: item, viewport: collectionView.bounds, center: center)
        guard target != collectionView.contentOffset.y else { return }
        if animated { setInteractionFrozen(true) }
        collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: animated)
        if !animated { collectionView.layoutIfNeeded() }
    }

    func setTransitioning(_ active: Bool) {
        transitioning = active
        if !active { flushRatios() }
    }

    private func setInteractionFrozen(_ active: Bool) {
        interactionFrozen = active
        if !active { flushRatios() }
    }

    func setCardHidden(_ hidden: Bool, index: Int) {
        hiddenCard = hidden ? index : nil
        guard let item = positions[index] else { return }
        let path = IndexPath(item: item, section: 0)
        (collectionView.cellForItem(at: path) as? IllustPageCell)?.setCovered(hidden)
    }

    private func queueRatio(_ ratio: CGFloat, for item: Int) {
        guard ratio.isFinite, ratio > 0 else { return }
        pendingRatios[item] = ratio
        guard !ratioUpdateScheduled else { return }
        ratioUpdateScheduled = true
        Task { @MainActor [weak self] in
            self?.ratioUpdateScheduled = false
            self?.flushRatios()
        }
    }

    private func flushRatios() {
        guard !transitioning && !interactionFrozen, !pendingRatios.isEmpty else { return }
        let anchor = readingAnchor()
        let visibleEnd = collectionView.indexPathsForVisibleItems.map(\.item).max() ?? -1
        waterfallLayout.update(pendingRatios, preservingThrough: visibleEnd)
        pendingRatios.removeAll(keepingCapacity: true)
        collectionView.layoutIfNeeded()
        if let anchor { restore(anchor) }
        if viewer != nil { reveal(selectedPage, animated: false) }
    }

    private func readingAnchor() -> ReadingAnchor? {
        guard !collectionView.bounds.isEmpty else { return nil }
        let frames = waterfallLayout.geometry.frames
        let visible = collectionView.indexPathsForVisibleItems.map(\.item).filter { frames.indices.contains($0) }
        let selected = positions[selectedPage].flatMap { visible.contains($0) ? $0 : nil }
        let center = collectionView.bounds.midY
        guard let item = selected ?? visible.min(by: { abs(frames[$0].midY - center) < abs(frames[$1].midY - center) }) else { return nil }
        return ReadingAnchor(index: item, offset: frames[item].minY - collectionView.contentOffset.y)
    }

    private func restore(_ anchor: ReadingAnchor) {
        let geometry = waterfallLayout.geometry
        guard geometry.frames.indices.contains(anchor.index) else { return }
        let target = geometry.frames[anchor.index].minY - anchor.offset
        let offset = max(0, min(target, geometry.height - collectionView.bounds.height))
        if collectionView.contentOffset.y != offset { collectionView.contentOffset = CGPoint(x: 0, y: offset) }
    }

    private func prefetchAroundVisible() {
        guard prefetchCount != 0, !pages.isEmpty else { return }
        let visible = collectionView.indexPathsForVisibleItems.map(\.item)
        guard let first = visible.min(), let last = visible.max() else { return }
        let velocity = collectionView.panGestureRecognizer.velocity(in: collectionView).y
        let forward = velocity < 0 || (velocity == 0 && collectionView.contentOffset.y > (lastPrefetchOffset ?? -.greatestFiniteMagnitude))
        let key = PrefetchKey(first: first, last: last, forward: forward)
        guard key != lastPrefetchKey else { return }
        lastPrefetchKey = key
        lastPrefetchOffset = collectionView.contentOffset.y
        let extra = prefetchCount < 0 ? pages.count : prefetchCount
        let range: Range<Int>
        if forward {
            let lower = min(pages.count, last + 1)
            let upper = min(pages.count, last + extra + 1)
            range = lower ..< upper
        } else {
            let lower = max(0, first - extra)
            let upper = first
            range = lower ..< upper
        }
        guard !range.isEmpty else { return }
        IllustPageCell.prefetch(range.map { pages[$0] })
    }
}

extension IllustPagesController: UICollectionViewDataSource, UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        pages.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "illust-page", for: indexPath)
        guard let cell = cell as? IllustPageCell else { preconditionFailure() }
        let page = pages[indexPath.item]
        let covered = hiddenCard == page.index
        cell.configure(
            page: page,
            total: (pages.last?.index ?? 0) + 1,
            sources: sources,
            selected: page.index == selectedPage,
            covered: covered,
            onRatio: { [weak self] ratio in
                self?.queueRatio(ratio, for: indexPath.item)
            }
        )
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard pages.indices.contains(indexPath.item), viewer == nil, !transitioning else { return }
        select(pages[indexPath.item].index)
        let viewerPages = pages.map { page in
            ViewerPage(
                index: page.index,
                imageURL: page.fullURL,
                fallbackURLs: page.fallbackURLs,
                aspectRatio: sources.aspectRatio(for: page.index) ?? page.estimatedAspectRatio
            )
        }
        let controller = ImageViewerController(
            pages: viewerPages,
            position: indexPath.item,
            sources: sources,
            ugoiraStore: nil
        )
        controller.onPageChange = { [weak self] index in
            guard let self else { return }
            self.select(index)
            self.reveal(index, animated: false)
        }
        controller.onFinish = { [weak self, weak controller] in
            guard let self, self.viewer === controller else { return }
            self.viewer = nil
        }
        viewer = controller
        setTransitioning(true)
        controller.onReady = { [weak self] in self?.setTransitioning(false) }
        present(controller, animated: true)
    }

    private func select(_ index: Int) {
        selectedPage = index
        for case let cell as IllustPageCell in collectionView.visibleCells {
            guard let path = collectionView.indexPath(for: cell) else { continue }
            cell.setCurrent(pages[path.item].index == index)
        }
        onPageChange(index)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        setInteractionFrozen(true)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { setInteractionFrozen(false) }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        setInteractionFrozen(false)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        setInteractionFrozen(false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        prefetchAroundVisible()
    }
}
#endif
