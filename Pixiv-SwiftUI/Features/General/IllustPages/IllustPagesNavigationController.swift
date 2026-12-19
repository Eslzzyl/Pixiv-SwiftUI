#if os(iOS)
import UIKit

final class IllustPagesNavigationController: UINavigationController {
    var onClose: (() -> Void)?
    private let grid: IllustPagesController
    private let detailSources: ViewerSources
    private var interaction: UIPercentDrivenInteractiveTransition?
    private let edgePan = UIScreenEdgePanGestureRecognizer()

    init(grid: IllustPagesController, detailSources: ViewerSources, isEmpty: Bool) {
        self.grid = grid
        self.detailSources = detailSources
        super.init(rootViewController: grid)
        modalPresentationStyle = .custom
        transitioningDelegate = self
        grid.navigationItem.title = String(localized: "多页浏览")
        grid.navigationItem.largeTitleDisplayMode = .never
        let back = UIBarButtonItem(image: UIImage(systemName: "chevron.backward"), style: .plain, target: self, action: #selector(close))
        back.accessibilityLabel = String(localized: "关闭")
        grid.navigationItem.leftBarButtonItem = back
        let locate = UIBarButtonItem(image: UIImage(systemName: "scope"), style: .plain, target: self, action: #selector(locatePage))
        locate.accessibilityLabel = String(localized: "回到当前页")
        locate.isEnabled = !isEmpty
        grid.navigationItem.rightBarButtonItem = locate
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        edgePan.edges = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? .right : .left
        edgePan.addTarget(self, action: #selector(handleEdgePan))
        edgePan.delegate = self
        view.addGestureRecognizer(edgePan)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        onClose?()
        onClose = nil
    }

    private var canClose: Bool {
        !isBeingPresented && !isBeingDismissed && presentedViewController == nil && grid.presentedViewController == nil
    }

    override func accessibilityPerformEscape() -> Bool {
        guard canClose else { return false }
        close()
        return true
    }

    @objc private func close() {
        guard canClose else { return }
        dismiss(animated: true)
    }

    @objc private func locatePage() {
        grid.reveal(grid.selectedPage, animated: !UIAccessibility.isReduceMotionEnabled, center: true)
    }

    @objc private func handleEdgePan() {
        let direction: CGFloat = edgePan.edges == .left ? 1 : -1
        let width = max(view.bounds.width, 1)
        let distance = direction * edgePan.translation(in: view.window).x
        switch edgePan.state {
        case .began:
            let driver = UIPercentDrivenInteractiveTransition()
            driver.completionCurve = .easeOut
            interaction = driver
            dismiss(animated: true)
        case .changed:
            interaction?.update(min(max(distance / width, 0), 1))
        case .ended, .cancelled, .failed:
            let velocity = direction * edgePan.velocity(in: view.window).x
            if edgePan.state == .ended && distance + velocity * 0.18 > width * 0.4 {
                interaction?.finish()
            } else {
                interaction?.cancel()
            }
            interaction = nil
        default:
            break
        }
    }
}

extension IllustPagesNavigationController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        let velocity = edgePan.velocity(in: view)
        return canClose && abs(velocity.x) > abs(velocity.y)
    }
}

extension IllustPagesNavigationController: UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning {
    func presentationController(forPresented presented: UIViewController, presenting: UIViewController?, source: UIViewController) -> UIPresentationController? {
        IllustPagesPresentationController(presentedViewController: presented, presenting: presenting)
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController, source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        self
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        self
    }

    func interactionControllerForDismissal(using animator: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        interaction
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        UIAccessibility.isReduceMotionEnabled ? 0.18 : 0.35
    }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        let entering = context.viewController(forKey: .to) === self
        let container = context.containerView
        guard let surface = context.view(forKey: entering ? .to : .from) else {
            context.completeTransition(false)
            return
        }
        if entering {
            surface.frame = context.finalFrame(for: self)
            container.addSubview(surface)
            surface.layoutIfNeeded()
            surface.alpha = 0
        }
        let index = grid.selectedPage
        if entering { grid.reveal(index, animated: false) }
        grid.setTransitioning(true)
        let flight = makeFlight(for: index, entering: entering, in: container)
        let curve: UIView.AnimationOptions = context.isInteractive ? .curveLinear : .curveEaseInOut
        UIView.animate(withDuration: transitionDuration(using: context), delay: 0, options: curve) {
            surface.alpha = entering ? 1 : 0
            if let flight {
                flight.image.frame = flight.destination
                flight.image.layer.cornerRadius = flight.radius
            }
        } completion: { [self] _ in
            let completed = !context.transitionWasCancelled
            if flight != nil {
                detailSources.cover(nil)
                grid.setCardHidden(false, index: index)
                flight?.image.removeFromSuperview()
            }
            if !completed { surface.alpha = entering ? 0 : 1 }
            grid.setTransitioning(false)
            context.completeTransition(completed)
        }
    }

    private struct Flight {
        let image: UIImageView
        let destination: CGRect
        let radius: CGFloat
    }

    private func makeFlight(for index: Int, entering: Bool, in container: UIView) -> Flight? {
        guard !UIAccessibility.isReduceMotionEnabled,
              let detail = detailSources.visibleSource(for: index),
              let card = grid.sources.visibleSource(for: index),
              let image = detailSources.image(for: index) ?? card.image else { return nil }
        let large = detail.convert(detail.bounds, to: container)
        let small = card.convert(card.bounds, to: container)
        guard large.intersects(container.bounds), small.intersects(container.bounds) else { return nil }
        let moving = UIImageView(image: image)
        moving.frame = entering ? large : small
        moving.clipsToBounds = true
        moving.layer.cornerCurve = card.layer.cornerCurve
        moving.layer.cornerRadius = entering ? 0 : card.layer.cornerRadius
        container.addSubview(moving)
        if entering && card.image == nil { card.image = image }
        detailSources.cover(index)
        grid.setCardHidden(true, index: index)
        return Flight(image: moving, destination: entering ? small : large, radius: entering ? card.layer.cornerRadius : 0)
    }
}

private final class IllustPagesPresentationController: UIPresentationController {
    override var shouldRemovePresentersView: Bool { false }
}
#endif
