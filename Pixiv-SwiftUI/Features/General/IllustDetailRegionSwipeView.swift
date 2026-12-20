#if os(iOS)
import SwiftUI
import UIKit

private enum IllustSwipeRegion {
    case content
    case embeddedScroll
    case pages(first: Bool, last: Bool)

    static func isBackEdge(x: CGFloat, width: CGFloat, rightToLeft: Bool) -> Bool {
        (rightToLeft ? width - x : x) <= 24
    }

    func switchesIllust(velocityX: CGFloat) -> Bool {
        switch self {
        case .content: true
        case .embeddedScroll: false
        case .pages(let first, let last): first && velocityX > 0 || last && velocityX < 0
        }
    }
}

struct IllustDetailRegionSwipeView: UIViewRepresentable {
    let excludedFrame: CGRect
    let fallbackAspectRatio: CGFloat
    let isMultiPage: Bool
    let isFirstPage: Bool
    let isLastPage: Bool
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat) -> Void
    let onCancelled: () -> Void

    init(
        excludedFrame: CGRect = .zero,
        fallbackAspectRatio: CGFloat = 1.0,
        isMultiPage: Bool = false,
        isFirstPage: Bool = true,
        isLastPage: Bool = true,
        onChanged: @escaping (CGFloat) -> Void,
        onEnded: @escaping (CGFloat, CGFloat) -> Void,
        onCancelled: @escaping () -> Void
    ) {
        self.excludedFrame = excludedFrame
        self.fallbackAspectRatio = fallbackAspectRatio
        self.isMultiPage = isMultiPage
        self.isFirstPage = isFirstPage
        self.isLastPage = isLastPage
        self.onChanged = onChanged
        self.onEnded = onEnded
        self.onCancelled = onCancelled
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            excludedFrame: excludedFrame,
            fallbackAspectRatio: fallbackAspectRatio,
            isMultiPage: isMultiPage,
            isFirstPage: isFirstPage,
            isLastPage: isLastPage,
            onChanged: onChanged,
            onEnded: onEnded,
            onCancelled: onCancelled
        )
    }

    func makeUIView(context: Context) -> SwipeCaptureView {
        let view = SwipeCaptureView(coordinator: context.coordinator)
        context.coordinator.captureViewReference = view
        return view
    }

    func updateUIView(_ uiView: SwipeCaptureView, context: Context) {
        context.coordinator.excludedFrame = excludedFrame
        context.coordinator.fallbackAspectRatio = fallbackAspectRatio
        context.coordinator.isMultiPage = isMultiPage
        context.coordinator.isFirstPage = isFirstPage
        context.coordinator.isLastPage = isLastPage
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        context.coordinator.onCancelled = onCancelled
        context.coordinator.captureViewReference = uiView
        uiView.coordinateNavigationGesturesIfNeeded()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var excludedFrame: CGRect
        var fallbackAspectRatio: CGFloat
        var isMultiPage: Bool
        var isFirstPage: Bool
        var isLastPage: Bool
        var onChanged: (CGFloat) -> Void
        var onEnded: (CGFloat, CGFloat) -> Void
        var onCancelled: () -> Void
        private var isDrivingPagingGesture = false
        private var region = IllustSwipeRegion.content
        weak var captureViewReference: SwipeCaptureView?

        init(
            excludedFrame: CGRect,
            fallbackAspectRatio: CGFloat,
            isMultiPage: Bool,
            isFirstPage: Bool,
            isLastPage: Bool,
            onChanged: @escaping (CGFloat) -> Void,
            onEnded: @escaping (CGFloat, CGFloat) -> Void,
            onCancelled: @escaping () -> Void
        ) {
            self.excludedFrame = excludedFrame
            self.fallbackAspectRatio = fallbackAspectRatio
            self.isMultiPage = isMultiPage
            self.isFirstPage = isFirstPage
            self.isLastPage = isLastPage
            self.onChanged = onChanged
            self.onEnded = onEnded
            self.onCancelled = onCancelled
        }

        @objc func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let view = pan.view, captureViewReference?.isCurrentContent == true else {
                cancelActiveGesture()
                return
            }

            switch pan.state {
            case .began:
                isDrivingPagingGesture = region.switchesIllust(velocityX: pan.velocity(in: view).x)
                fallthrough
            case .changed:
                if isDrivingPagingGesture {
                    onChanged(pan.translation(in: view).x)
                }
            case .ended:
                if isDrivingPagingGesture {
                    isDrivingPagingGesture = false
                    onEnded(pan.translation(in: view).x, pan.velocity(in: view).x)
                }
            case .cancelled, .failed:
                cancelActiveGesture()
            default:
                break
            }
        }

        func cancelActiveGesture() {
            guard isDrivingPagingGesture else { return }
            isDrivingPagingGesture = false
            onCancelled()
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  captureViewReference?.isCurrentContent == true else { return false }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let view = gestureRecognizer.view, captureViewReference?.isCurrentContent == true else { return false }
            let location = touch.location(in: view)
            guard !IllustSwipeRegion.isBackEdge(
                x: location.x,
                width: view.bounds.width,
                rightToLeft: view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            ) else { return false }

            if isMultiPage, isLocationInsideImage(location, in: view) {
                region = .pages(first: isFirstPage, last: isLastPage)
            } else {
                region = .content
            }
            var ancestor = touch.view
            while let candidate = ancestor, candidate !== view {
                if let scroll = candidate as? UIScrollView {
                    if scroll.zoomScale > scroll.minimumZoomScale + 0.01 {
                        region = .embeddedScroll
                        break
                    }
                    if case .content = region, hasHorizontalContent(scroll) {
                        region = .embeddedScroll
                        break
                    }
                }
                ancestor = candidate.superview
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if let navigation = captureViewReference?.navigationController {
                if #available(iOS 26.0, *), otherGestureRecognizer === navigation.interactiveContentPopGestureRecognizer {
                    return true
                }
                if otherGestureRecognizer.view === navigation.view,
                   otherGestureRecognizer is UIPanGestureRecognizer,
                   !(otherGestureRecognizer is UIScreenEdgePanGestureRecognizer) {
                    return true
                }
            }
            guard let scroll = otherGestureRecognizer.view as? UIScrollView,
                  otherGestureRecognizer === scroll.panGestureRecognizer,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            if hasVerticalContent(scroll) && !hasHorizontalContent(scroll) { return true }
            return region.switchesIllust(velocityX: pan.velocity(in: pan.view).x)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard let scroll = otherGestureRecognizer.view as? UIScrollView,
                  otherGestureRecognizer === scroll.panGestureRecognizer,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            return !region.switchesIllust(velocityX: pan.velocity(in: pan.view).x)
        }

        private func hasHorizontalContent(_ scrollView: UIScrollView) -> Bool {
            scrollView.alwaysBounceHorizontal
                || scrollView.contentSize.width > scrollView.bounds.width + 1
        }

        private func hasVerticalContent(_ scrollView: UIScrollView) -> Bool {
            scrollView.alwaysBounceVertical
                || scrollView.contentSize.height > scrollView.bounds.height + 1
        }

        private func isLocationInsideImage(_ location: CGPoint, in view: UIView) -> Bool {
            guard let window = view.window else { return false }
            let windowLocation = view.convert(location, to: window)
            if excludedFrame != .zero {
                return excludedFrame.contains(windowLocation)
            }

            let safeTop = window.safeAreaInsets.top
            let estimatedHeight = view.bounds.width / max(fallbackAspectRatio, 0.1)
            let estimatedRect = CGRect(x: 0, y: safeTop, width: view.bounds.width, height: estimatedHeight)
            return estimatedRect.contains(windowLocation)
        }
    }

    final class SwipeCaptureView: UIView {
        private let coordinator: Coordinator
        fileprivate let panGestureRecognizer: UIPanGestureRecognizer
        private weak var coordinatedViewController: UIViewController?

        init(coordinator: Coordinator) {
            self.coordinator = coordinator
            panGestureRecognizer = UIPanGestureRecognizer()
            super.init(frame: .zero)
            backgroundColor = .clear
            isUserInteractionEnabled = false
            panGestureRecognizer.addTarget(coordinator, action: #selector(Coordinator.handlePan(_:)))
            panGestureRecognizer.delegate = coordinator
            panGestureRecognizer.cancelsTouchesInView = false
            panGestureRecognizer.maximumNumberOfTouches = 1
            coordinator.captureViewReference = self
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            coordinateNavigationGesturesIfNeeded()
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            coordinateNavigationGesturesIfNeeded()
        }

        func coordinateNavigationGesturesIfNeeded() {
            guard window != nil, let target = parentViewController else {
                detachNavigationGesture()
                return
            }
            guard coordinatedViewController !== target || panGestureRecognizer.view !== target.view else { return }
            detachNavigationGesture()
            coordinatedViewController = target
            target.view.addGestureRecognizer(panGestureRecognizer)
        }

        private func detachNavigationGesture() {
            coordinator.cancelActiveGesture()
            panGestureRecognizer.view?.removeGestureRecognizer(panGestureRecognizer)
            coordinatedViewController = nil
        }

        fileprivate var navigationController: UINavigationController? {
            coordinatedViewController?.navigationController
        }

        fileprivate var isCurrentContent: Bool {
            guard let host = coordinatedViewController, window != nil,
                  host.presentedViewController == nil else { return false }
            guard let navigationController else { return true }
            guard let top = navigationController.topViewController else { return false }
            return host === top || host.view.isDescendant(of: top.view)
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            if newWindow == nil {
                detachNavigationGesture()
            }
            super.willMove(toWindow: newWindow)
        }

        private var parentViewController: UIViewController? {
            var responder: UIResponder? = self
            while let nextResponder = responder?.next {
                if let viewController = nextResponder as? UIViewController {
                    return viewController
                }
                responder = nextResponder
            }
            return nil
        }
    }
}

#Preview("详情区域手势") {
    Color.clear
        .frame(height: 120)
        .background {
            IllustDetailRegionSwipeView(
                onChanged: { _ in },
                onEnded: { _, _ in },
                onCancelled: { }
            )
        }
}
#endif
