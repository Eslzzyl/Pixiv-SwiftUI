#if os(iOS)
import UIKit

@MainActor
final class ViewerTransition: NSObject {
    private let source: () -> UIView?
    private let imageRect: () -> CGRect
    private let canDismiss: () -> Bool
    private weak var viewer: UIViewController?
    private let backdrop = UIView()
    private let pan = UIPanGestureRecognizer()
    private var context: UIViewControllerContextTransitioning?
    private var isInteractive = false
    private weak var entrance: UIViewPropertyAnimator?
    private var initialTransform = CGAffineTransform.identity
    private var initialOpacity: CGFloat = 1

    init(source: @escaping () -> UIView?, imageRect: @escaping () -> CGRect, canDismiss: @escaping () -> Bool) {
        self.source = source
        self.imageRect = imageRect
        self.canDismiss = canDismiss
    }

    func configure(_ controller: UIViewController) {
        viewer = controller
        controller.view.backgroundColor = .clear
        controller.view.isOpaque = false
        controller.modalPresentationStyle = .custom
        controller.transitioningDelegate = self
        pan.addTarget(self, action: #selector(handlePan))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        controller.view.addGestureRecognizer(pan)
    }

    static func transform(image: CGRect, target: CGRect, center: CGPoint, bounds: CGRect) -> CGAffineTransform? {
        guard !image.isEmpty, !target.isEmpty else { return nil }
        let scaleX = target.width / image.width
        let scaleY = target.height / image.height
        let deltaX = target.midX - center.x - (image.midX - bounds.midX) * scaleX
        let deltaY = target.midY - center.y - (image.midY - bounds.midY) * scaleY
        return CGAffineTransform(translationX: deltaX, y: deltaY).scaledBy(x: scaleX, y: scaleY)
    }

    private func targetTransform(in container: UIView) -> CGAffineTransform? {
        guard !UIAccessibility.isReduceMotionEnabled, let source = source(), let view = viewer?.view else { return nil }
        let target = source.convert(source.bounds, to: container)
        guard target.intersects(container.bounds) else { return nil }
        return Self.transform(image: imageRect(), target: target, center: view.center, bounds: view.bounds)
    }

    private func animate(entering: Bool = false, velocity: CGVector = .zero, changes: @escaping () -> Void, completion: @escaping () -> Void) {
        let animator: UIViewPropertyAnimator
        if UIAccessibility.isReduceMotionEnabled {
            animator = UIViewPropertyAnimator(duration: 0.18, curve: .easeOut)
        } else {
            let spring = UISpringTimingParameters(dampingRatio: 1, initialVelocity: velocity)
            animator = UIViewPropertyAnimator(duration: 0.36, timingParameters: spring)
        }
        if entering { entrance = animator }
        animator.isUserInteractionEnabled = entering
        animator.addAnimations(changes)
        animator.addCompletion { _ in completion() }
        animator.startAnimation()
    }
}

extension ViewerTransition: UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning {
    func presentationController(forPresented presented: UIViewController, presenting: UIViewController?, source: UIViewController) -> UIPresentationController? {
        ViewerPresentationController(presentedViewController: presented, presenting: presenting)
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController, source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        self
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        self
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        UIAccessibility.isReduceMotionEnabled ? 0.18 : 0.36
    }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        let entering = context.viewController(forKey: .to) === viewer
        let container = context.containerView
        guard let view = context.view(forKey: entering ? .to : .from) else {
            context.completeTransition(false)
            return
        }
        if entering {
            backdrop.frame = container.bounds
            backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            backdrop.backgroundColor = .black
            backdrop.alpha = 0
            container.addSubview(backdrop)
            container.addSubview(view)
            view.frame = container.bounds
            view.layoutIfNeeded()
        }
        let target = targetTransform(in: container)
        if entering {
            view.transform = target ?? .identity
            view.alpha = target == nil ? 0 : 1
        }
        animate(entering: entering) {
            view.transform = entering ? .identity : (target ?? .identity)
            view.alpha = entering || target != nil ? 1 : 0
            self.backdrop.alpha = entering ? 1 : 0
        } completion: {
            let completed = !context.transitionWasCancelled
            if entering != completed { self.backdrop.removeFromSuperview() }
            context.completeTransition(completed)
        }
    }
}

extension ViewerTransition: UIGestureRecognizerDelegate, UIViewControllerInteractiveTransitioning {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let viewer, !viewer.isBeingDismissed,
              !viewer.isBeingPresented || entrance?.isRunning == true,
              viewer.presentingViewController != nil, canDismiss() else { return false }
        let velocity = pan.velocity(in: viewer.view.window)
        return abs(velocity.y) > abs(velocity.x)
    }

    func interactionControllerForDismissal(using animator: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        isInteractive ? self : nil
    }

    func startInteractiveTransition(_ transitionContext: UIViewControllerContextTransitioning) {
        context = transitionContext
        updatePan()
    }

    @objc private func handlePan() {
        if pan.state == .began {
            guard let viewer else { return }
            if let entrance, entrance.isRunning {
                entrance.stopAnimation(false)
                entrance.finishAnimation(at: .current)
            }
            initialTransform = viewer.view.transform
            initialOpacity = backdrop.alpha
            isInteractive = true
            viewer.dismiss(animated: true)
        } else {
            updatePan()
        }
    }

    private func updatePan() {
        guard let context, isInteractive else { return }
        guard let view = context.view(forKey: .from) else {
            isInteractive = false
            self.context = nil
            context.cancelInteractiveTransition()
            context.completeTransition(false)
            return
        }
        let container = context.containerView
        let delta = pan.translation(in: container)
        let height = max(1, container.bounds.height)
        let progress = min(abs(delta.y) / (height * 0.55), 1)
        if pan.state == .began || pan.state == .changed {
            if !UIAccessibility.isReduceMotionEnabled {
                let scale = 1 - progress * 0.24
                let finger = pan.location(in: container)
                let x = delta.x + initialTransform.tx * scale + (finger.x - delta.x - view.center.x) * (1 - scale)
                let y = delta.y + initialTransform.ty * scale + (finger.y - delta.y - view.center.y) * (1 - scale)
                view.transform = CGAffineTransform(translationX: x, y: y)
                    .scaledBy(x: initialTransform.a * scale, y: initialTransform.d * scale)
            }
            backdrop.alpha = initialOpacity * (1 - progress)
            context.updateInteractiveTransition(progress)
            return
        }

        isInteractive = false
        self.context = nil
        let velocity = pan.velocity(in: container)
        let outward = delta.y < 0 ? -velocity.y : velocity.y
        let projected = abs(delta.y) + outward * 0.16
        let finish = pan.state == .ended && outward > -350 && projected > height * 0.16
        let target = finish ? targetTransform(in: container) : .identity
        let end = target ?? view.transform
        let initialVelocity = CGVector(
            dx: normalized(velocity.x, over: end.tx - view.transform.tx),
            dy: normalized(velocity.y, over: end.ty - view.transform.ty)
        )
        if finish { context.finishInteractiveTransition() } else { context.cancelInteractiveTransition() }
        animate(velocity: initialVelocity) {
            view.transform = end
            view.alpha = target == nil ? 0 : 1
            self.backdrop.alpha = finish ? 0 : 1
        } completion: {
            if finish { self.backdrop.removeFromSuperview() }
            context.completeTransition(finish)
        }
    }

    private func normalized(_ velocity: CGFloat, over distance: CGFloat) -> CGFloat {
        abs(distance) < 1 ? 0 : min(3, max(-3, velocity / distance))
    }
}

private final class ViewerPresentationController: UIPresentationController {
    override var shouldRemovePresentersView: Bool { false }
}
#endif
