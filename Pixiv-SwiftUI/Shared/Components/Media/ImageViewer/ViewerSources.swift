#if os(iOS)
import SwiftUI
import UIKit

@MainActor @Observable
final class ViewerSources {
    private final class Entry {
        weak var anchor: UIImageView?
        var isCard = false
        weak var image: UIImage?
        weak var fullscreenImage: UIImage?
        var aspectRatio: CGFloat?

        var transitionImage: UIImage? { image ?? fullscreenImage }
    }

    @ObservationIgnored private var entries: [Int: Entry] = [:]
    @ObservationIgnored var prepareSource: ((Int) -> Void)?
    @ObservationIgnored var onCoverChange: ((Int?) -> Void)?
    @ObservationIgnored private(set) var playbackIndex = 0
    fileprivate(set) var coveredIndex: Int?

    private func entry(for index: Int) -> Entry {
        if let entry = entries[index] { return entry }
        let entry = Entry()
        entries[index] = entry
        return entry
    }

    func source(for index: Int) -> UIView? {
        prepareSource?(index)
        return visibleSource(for: index)
    }

    func visibleSource(for index: Int) -> UIImageView? {
        guard let anchor = entries[index]?.anchor,
              let window = anchor.window, !anchor.bounds.isEmpty else { return nil }
        let frame = anchor.convert(anchor.bounds, to: window)
        guard window.bounds.intersects(frame) else { return nil }
        var ancestor = anchor.superview
        while let view = ancestor, view !== window {
            if view.clipsToBounds, !view.convert(view.bounds, to: window).intersects(frame) { return nil }
            ancestor = view.superview
        }
        return anchor
    }

    func image(for index: Int) -> UIImage? {
        guard let entry = entries[index] else { return nil }
        return entry.isCard ? entry.anchor?.image ?? entry.image : entry.image
    }

    func aspectRatio(for index: Int) -> CGFloat? {
        entries[index]?.aspectRatio
    }

    func recordFrame(_ image: UIImage, at position: Int, for index: Int) {
        playbackIndex = position
        entry(for: index).image = image
    }

    func record(_ image: UIImage, for index: Int, fullscreen: Bool = false) {
        let entry = entry(for: index)
        if fullscreen {
            entry.fullscreenImage = image
        } else {
            entry.image = image
            if image.size.width > 0, image.size.height > 0 {
                entry.aspectRatio = image.size.width / image.size.height
            }
        }
    }

    func registerCard(_ anchor: UIImageView, for index: Int) {
        let entry = entry(for: index)
        entry.isCard = true
        entry.anchor = anchor
    }

    func unregisterCard(_ anchor: UIImageView, for index: Int) {
        guard let entry = entries[index], entry.anchor === anchor else { return }
        entry.anchor = nil
    }

    fileprivate func register(_ view: UIImageView, for index: Int, covered: Bool) {
        let entry = entry(for: index)
        entry.anchor = view
        if !covered { view.image = nil }
    }

    func cover(_ index: Int?) {
        guard index != coveredIndex else { return }
        if index == nil, let coveredIndex, let previous = entries[coveredIndex] {
            if !previous.isCard || previous.anchor?.image == nil {
                previous.anchor?.image = previous.transitionImage
            }
            previous.fullscreenImage = nil
        }
        if let index, let entry = entries[index], !entry.isCard { entry.anchor?.image = nil }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { coveredIndex = index }
        onCoverChange?(index)
    }
}

struct ViewerImageSink {
    let sources: ViewerSources
    let index: Int
    var isFullscreen = false

    @MainActor func callAsFunction(_ image: UIImage) {
        sources.record(image, for: index, fullscreen: isFullscreen)
    }
}

extension EnvironmentValues {
    @Entry var viewerImageSink: ViewerImageSink?
}

private struct ViewerAnchor: UIViewRepresentable {
    let sources: ViewerSources
    let index: Int
    let covered: Bool

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleToFill
        view.clipsToBounds = true
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        sources.register(view, for: index, covered: covered)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIImageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
}

private struct ViewerSourceModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let sources: ViewerSources
    let index: Int

    func body(content: Content) -> some View {
        let covered = sources.coveredIndex == index
        content
            .environment(\.viewerImageSink, ViewerImageSink(sources: sources, index: index))
            .opacity(covered && !reduceMotion ? 0 : 1)
            .overlay {
                ViewerAnchor(sources: sources, index: index, covered: covered)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func viewerSource(_ sources: ViewerSources, index: Int) -> some View {
        modifier(ViewerSourceModifier(sources: sources, index: index))
    }
}
#endif
