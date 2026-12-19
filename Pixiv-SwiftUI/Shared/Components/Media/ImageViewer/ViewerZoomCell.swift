#if os(iOS)
import UIKit

private final class ViewerZoomScrollView: UIScrollView {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panGestureRecognizer else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        let zoomed = zoomScale > minimumZoomScale + 0.015
        let pinching = pinchGestureRecognizer?.state == .began || pinchGestureRecognizer?.state == .changed
        return zoomed || pinching
    }
}

@MainActor
final class ViewerZoomCell: UICollectionViewCell, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private let scrollView = ViewerZoomScrollView()
    private var mediaView: UIView?
    private var aspectRatio: CGFloat = 1
    private var lastLayoutSize: CGSize = .zero
    private var hasLaidOutMedia = false
    private var isZooming = false
    private var isPanActive = false
    private var isPinchActive = false
    private var isZoomAnimationActive = false
    private var isRelayingOut = false
    private let minimumScaleEpsilon: CGFloat = 0.015
    private var imageSize: CGSize = .zero

    var onSingleTap: (() -> Void)?
    var onInteractionChange: (() -> Void)?
    var onReuse: (() -> Void)?

    private(set) var allowsDismissal = true

    var imageRect: CGRect {
        guard let mediaView else { return .zero }
        return mediaView.convert(mediaView.bounds, to: self)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureScrollView()
        configureTapRecognizers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureScrollView()
        configureTapRecognizers()
    }

    func install(_ view: UIView, aspectRatio: CGFloat) {
        mediaView?.removeFromSuperview()
        mediaView = view
        self.aspectRatio = sanitizedAspectRatio(aspectRatio)
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = true
        view.isUserInteractionEnabled = true
        scrollView.addSubview(view)
        hasLaidOutMedia = false
        lastLayoutSize = .zero
        setNeedsLayout()
        layoutIfNeeded()
        refreshInteractionState()
    }

    func updateImageSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        imageSize = size
        let ratio = size.width / size.height
        if ratio != aspectRatio {
            aspectRatio = ratio
            hasLaidOutMedia = false
            setNeedsLayout()
        } else {
            updateZoomLimit(for: fittedSize())
        }
    }

    private func updateZoomLimit(for fit: CGSize) {
        guard fit.width > 0 else { return }
        let nativeScale = imageSize.width / (fit.width * max(1, traitCollection.displayScale))
        scrollView.maximumZoomScale = max(5, nativeScale * 2, scrollView.zoomScale)
    }

    func resetZoom(animated: Bool) {
        guard mediaView != nil else { return }
        if scrollView.zoomScale == scrollView.minimumZoomScale {
            isZoomAnimationActive = false
            centerContent()
            setCenteredContentOffset()
            refreshInteractionState()
            return
        }
        if animated {
            isZoomAnimationActive = true
            refreshInteractionState()
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
        } else {
            isZoomAnimationActive = false
            isRelayingOut = true
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
            centerContent()
            setCenteredContentOffset()
            isRelayingOut = false
            refreshInteractionState()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard mediaView != nil, bounds.width > 0, bounds.height > 0 else { return }
        let size = bounds.size
        guard !hasLaidOutMedia || size != lastLayoutSize else {
            centerContent()
            return
        }

        let previousZoomScale = scrollView.zoomScale
        let focus = captureFocus()
        scrollView.frame = contentView.bounds
        lastLayoutSize = size
        hasLaidOutMedia = true
        applyGeometry(zoomScale: previousZoomScale, focus: focus)
    }

    override func prepareForReuse() {
        onReuse?()
        onSingleTap = nil
        onInteractionChange = nil
        onReuse = nil
        mediaView?.removeFromSuperview()
        mediaView = nil
        isZooming = false
        isPanActive = false
        isPinchActive = false
        isZoomAnimationActive = false
        hasLaidOutMedia = false
        lastLayoutSize = .zero
        isRelayingOut = true
        scrollView.setZoomScale(1, animated: false)
        scrollView.contentInset = .zero
        scrollView.contentSize = .zero
        scrollView.contentOffset = .zero
        isRelayingOut = false
        imageSize = .zero
        allowsDismissal = true
        super.prepareForReuse()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        mediaView
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        isZooming = true
        isZoomAnimationActive = false
        refreshInteractionState()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        guard !isRelayingOut else { return }
        centerContent()
        refreshInteractionState()
    }

    func scrollViewDidEndZooming(
        _ scrollView: UIScrollView,
        with view: UIView?,
        atScale scale: CGFloat
    ) {
        guard !isRelayingOut else { return }
        if scale <= scrollView.minimumZoomScale + minimumScaleEpsilon {
            isRelayingOut = true
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
            centerContent()
            setCenteredContentOffset()
            isRelayingOut = false
        }
        isZooming = false
        isZoomAnimationActive = false
        refreshInteractionState()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        isPanActive = true
        refreshInteractionState()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        isPanActive = decelerate
        refreshInteractionState()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        isPanActive = false
        refreshInteractionState()
    }

    @objc private func gestureStateDidChange(_ gesture: UIGestureRecognizer) {
        let active = gesture.state == .began || gesture.state == .changed
        if gesture === scrollView.panGestureRecognizer {
            isPanActive = active
        } else if gesture === scrollView.pinchGestureRecognizer {
            isPinchActive = active
        }
        refreshInteractionState()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard mediaView != nil else { return }
        if scrollView.zoomScale > scrollView.minimumZoomScale + minimumScaleEpsilon {
            resetZoom(animated: true)
            return
        }

        let point = gesture.location(in: mediaView)
        let targetScale = min(scrollView.maximumZoomScale, 2.5)
        let targetSize = CGSize(
            width: scrollView.bounds.width / targetScale,
            height: scrollView.bounds.height / targetScale
        )
        let targetRect = CGRect(
            x: point.x - targetSize.width / 2,
            y: point.y - targetSize.height / 2,
            width: targetSize.width,
            height: targetSize.height
        )
        isZoomAnimationActive = true
        refreshInteractionState()
        scrollView.zoom(to: targetRect, animated: true)
    }

    @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
        guard !isPinchActive, !isZooming else { return }
        if scrollView.zoomScale > scrollView.minimumZoomScale + minimumScaleEpsilon {
            resetZoom(animated: true)
        } else if allowsDismissal {
            onSingleTap?()
        }
    }

    private func configureScrollView() {
        scrollView.delegate = self
        scrollView.frame = contentView.bounds
        scrollView.backgroundColor = .clear
        scrollView.scrollsToTop = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bounces = true
        scrollView.bouncesZoom = true
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 5
        scrollView.panGestureRecognizer.addTarget(self, action: #selector(gestureStateDidChange(_:)))
        scrollView.pinchGestureRecognizer?.addTarget(self, action: #selector(gestureStateDidChange(_:)))
        contentView.addSubview(scrollView)
    }

    private func configureTapRecognizers() {
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        doubleTap.cancelsTouchesInView = false

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.cancelsTouchesInView = false
        singleTap.require(toFail: doubleTap)

        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        imageRect.contains(touch.location(in: self))
    }

    private func applyGeometry(zoomScale: CGFloat, focus: CGPoint?) {
        guard let mediaView else { return }
        let fitSize = fittedSize()
        guard fitSize.width > 0, fitSize.height > 0 else { return }

        let normalizedFocus: CGPoint?
        if let focus, mediaView.bounds.width > 0, mediaView.bounds.height > 0 {
            normalizedFocus = CGPoint(
                x: focus.x / mediaView.bounds.width,
                y: focus.y / mediaView.bounds.height
            )
        } else {
            normalizedFocus = nil
        }

        updateZoomLimit(for: fitSize)
        let desiredZoom = min(max(zoomScale, scrollView.minimumZoomScale), scrollView.maximumZoomScale)
        isRelayingOut = true
        scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
        mediaView.frame = CGRect(origin: .zero, size: fitSize)
        scrollView.contentSize = fitSize
        centerContent()
        if desiredZoom > scrollView.minimumZoomScale + minimumScaleEpsilon {
            scrollView.setZoomScale(desiredZoom, animated: false)
            centerContent()
            if let normalizedFocus {
                let newFocus = CGPoint(
                    x: normalizedFocus.x * fitSize.width,
                    y: normalizedFocus.y * fitSize.height
                )
                setContentOffset(toKeep: newFocus)
            }
        } else {
            setCenteredContentOffset()
        }
        isRelayingOut = false
        refreshInteractionState()
    }

    private func fittedSize() -> CGSize {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let widthForHeight = bounds.height * aspectRatio
        if widthForHeight <= bounds.width {
            return CGSize(width: widthForHeight, height: bounds.height)
        }
        return CGSize(width: bounds.width, height: bounds.width / aspectRatio)
    }

    private func centerContent() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let contentSize = scrollView.contentSize
        let horizontalInset = max(0, (scrollView.bounds.width - contentSize.width) / 2)
        let verticalInset = max(0, (scrollView.bounds.height - contentSize.height) / 2)
        let newInset = UIEdgeInsets(
            top: verticalInset,
            left: horizontalInset,
            bottom: verticalInset,
            right: horizontalInset
        )
        if scrollView.contentInset != newInset {
            scrollView.contentInset = newInset
            scrollView.scrollIndicatorInsets = newInset
        }
    }

    private func setCenteredContentOffset() {
        scrollView.contentOffset = CGPoint(
            x: -scrollView.contentInset.left,
            y: -scrollView.contentInset.top
        )
    }

    private func captureFocus() -> CGPoint? {
        guard let mediaView, mediaView.bounds.width > 0, mediaView.bounds.height > 0 else { return nil }
        let center = CGPoint(x: scrollView.bounds.midX, y: scrollView.bounds.midY)
        return scrollView.convert(center, to: mediaView)
    }

    private func setContentOffset(toKeep point: CGPoint) {
        let scale = scrollView.zoomScale
        let scaledPoint = CGPoint(x: point.x * scale, y: point.y * scale)
        let targetOffset = CGPoint(
            x: scaledPoint.x - scrollView.bounds.width / 2,
            y: scaledPoint.y - scrollView.bounds.height / 2
        )
        let minX = -scrollView.contentInset.left
        let minY = -scrollView.contentInset.top
        let maxX = max(minX, scrollView.contentSize.width - scrollView.bounds.width + scrollView.contentInset.right)
        let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom)
        scrollView.contentOffset = CGPoint(
            x: min(max(targetOffset.x, minX), maxX),
            y: min(max(targetOffset.y, minY), maxY)
        )
    }

    private func refreshInteractionState() {
        guard !isRelayingOut else { return }
        let active = isZooming || isPanActive || isPinchActive || isZoomAnimationActive || scrollView.isDecelerating
        let value = scrollView.zoomScale == scrollView.minimumZoomScale && !active
        guard value != allowsDismissal else { return }
        allowsDismissal = value
        onInteractionChange?()
    }

    private func sanitizedAspectRatio(_ ratio: CGFloat) -> CGFloat {
        ratio.isFinite && ratio > 0 ? ratio : 1
    }
}
#endif
