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
    private struct TransitionTarget {
        let transform: CGAffineTransform
        let imageRect: CGRect
        let radius: CGFloat
    }
    private var clippingMask: UIView?
    private weak var interactiveSource: UIView?
    private var interactiveTarget: TransitionTarget?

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

    private func transitionTarget(in container: UIView, sourceView: UIView? = nil) -> TransitionTarget? {
        guard !UIAccessibility.isReduceMotionEnabled, let view = viewer?.view,
              let sourceView = sourceView ?? source() else { return nil }
        let target = sourceView.convert(sourceView.bounds, to: container)
        guard target.intersects(container.bounds) else { return nil }
        let image = imageRect()
        guard let transform = Self.transform(image: image, target: target, center: view.center, bounds: view.bounds) else {
            return nil
        }
        let scale = max(abs(target.width / image.width), abs(target.height / image.height))
        let radius = sourceView.layer.cornerRadius / max(scale, .ulpOfOne)
        return TransitionTarget(
            transform: transform,
            imageRect: image,
            radius: min(max(0, radius), min(image.width, image.height) / 2)
        )
    }

    private func setMask(on view: UIView, frame: CGRect, radius: CGFloat) {
        let mask = clippingMask ?? UIView()
        mask.backgroundColor = .white
        mask.isUserInteractionEnabled = false
        mask.clipsToBounds = true
        mask.frame = frame
        mask.layer.cornerRadius = radius
        if view.mask !== mask {
            view.mask = mask
        }
        clippingMask = mask
    }

    private func clearMask(from view: UIView) {
        guard view.mask === clippingMask else { return }
        view.mask = nil
        clippingMask = nil
    }

    private func updateMask(for view: UIView, target: TransitionTarget, progress: CGFloat) {
        guard target.radius > 0 else { return }
        let progress = min(1, max(0, progress))
        setMask(on: view, frame: target.imageRect, radius: target.radius * progress)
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
        let target = transitionTarget(in: container)
        if entering {
            view.transform = target?.transform ?? .identity
            view.alpha = target == nil ? 0 : 1
            if let target {
                updateMask(for: view, target: target, progress: 1)
            } else {
                clearMask(from: view)
            }
        } else if let target, target.radius > 0 {
            updateMask(for: view, target: target, progress: 0)
        } else {
            clearMask(from: view)
        }
        animate(entering: entering) {
            view.transform = entering ? .identity : (target?.transform ?? .identity)
            view.alpha = entering || target != nil ? 1 : 0
            if let target {
                self.updateMask(for: view, target: target, progress: entering ? 0 : 1)
            }
            self.backdrop.alpha = entering ? 1 : 0
        } completion: {
            let completed = !context.transitionWasCancelled
            self.clearMask(from: view)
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
        interactiveTarget = transitionTarget(in: transitionContext.containerView, sourceView: interactiveSource)
        if let view = transitionContext.view(forKey: .from), let interactiveTarget, interactiveTarget.radius > 0 {
            updateMask(for: view, target: interactiveTarget, progress: 0)
        }
        updatePan()
    }

    @objc private func handlePan() {
        if pan.state == .began {
            guard let viewer else { return }
            interactiveSource = source()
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
            interactiveSource = nil
            interactiveTarget = nil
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
            if let interactiveTarget {
                updateMask(for: view, target: interactiveTarget, progress: progress)
            } else {
                clearMask(from: view)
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
        let target = finish ? interactiveTarget ?? transitionTarget(in: container) : nil
        let end = target?.transform ?? (finish ? view.transform : .identity)
        let initialVelocity = CGVector(
            dx: normalized(velocity.x, over: end.tx - view.transform.tx),
            dy: normalized(velocity.y, over: end.ty - view.transform.ty)
        )
        if finish { context.finishInteractiveTransition() } else { context.cancelInteractiveTransition() }
        animate(velocity: initialVelocity) {
            view.transform = end
            view.alpha = finish && target == nil ? 0 : 1
            if let maskTarget = target ?? self.interactiveTarget {
                self.updateMask(for: view, target: maskTarget, progress: finish ? 1 : 0)
            }
            self.backdrop.alpha = finish ? 0 : 1
        } completion: {
            self.clearMask(from: view)
            if finish { self.backdrop.removeFromSuperview() }
            self.interactiveSource = nil
            self.interactiveTarget = nil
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
