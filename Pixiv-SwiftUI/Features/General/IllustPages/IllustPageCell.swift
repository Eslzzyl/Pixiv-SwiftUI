#if os(iOS)
import UIKit
import SwiftUI
import Kingfisher

@MainActor
final class IllustPageCell: UICollectionViewCell {
    let imageView: UIImageView

    private let badgeLabel = UILabel()
    private let selectionBorder = UIView()
    private var loadTask: Task<Void, Never>?
    private weak var registeredSources: ViewerSources?
    private var registeredIndex: Int?
    private var progressView: (UIView & UIContentView)?
    private var displayedPercent: Int?

    override init(frame: CGRect) {
        imageView = UIImageView()
        super.init(frame: frame)
        configureViews()
    }

    required init?(coder: NSCoder) {
        imageView = UIImageView()
        super.init(coder: coder)
        configureViews()
    }

    func configure(
        page: IllustPageDescriptor,
        total: Int,
        sources: ViewerSources,
        selected: Bool,
        covered: Bool,
        onRatio: @escaping (CGFloat) -> Void
    ) {
        reset()
        badgeLabel.text = " \(page.index + 1) / \(total) "
        accessibilityLabel = String.localizedStringWithFormat(
            String(localized: "第 %lld 页，共 %lld 页"),
            page.index + 1,
            total
        )
        accessibilityHint = String(localized: "查看大图")

        registeredSources = sources
        registeredIndex = page.index
        let seed = sources.image(for: page.index)
        sources.registerCard(imageView, for: page.index)
        setCurrent(selected)
        setCovered(covered)
        if let seed { apply(seed, onRatio: onRatio) }
        load(page, onRatio: onRatio)
    }

    func setCovered(_ covered: Bool) {
        contentView.isHidden = covered
        accessibilityElementsHidden = covered
    }

    func setCurrent(_ current: Bool) {
        selectionBorder.isHidden = !current
        accessibilityTraits = current ? [.button, .selected] : .button
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        selectionBorder.layer.borderColor = tintColor.cgColor
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        reset()
    }

    private func reset() {
        loadTask?.cancel()
        loadTask = nil
        if let registeredIndex {
            registeredSources?.unregisterCard(imageView, for: registeredIndex)
        }
        registeredSources = nil
        registeredIndex = nil
        imageView.image = nil
        clearProgress()
    }

    static func prefetch(_ pages: [IllustPageDescriptor]) {
        let sources = pages.compactMap { page -> Kingfisher.Source? in
            guard let url = URL(string: page.previewURL), !page.previewURL.isEmpty else { return nil }
            return .pixivNetwork(url, priority: ImageRequestPriority.prefetch)
        }
        guard !sources.isEmpty else { return }
        ImagePrefetchCoordinator.shared.enqueue(
            sources: sources,
            priority: ImageRequestPriority.prefetch,
            scope: .detail
        )
    }

    private func configureViews() {
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        isAccessibilityElement = true
        accessibilityTraits = [.button]

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = 12
        imageView.backgroundColor = UIColor.systemGray5
        imageView.isAccessibilityElement = false
        imageView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(imageView)

        badgeLabel.font = UIFontMetrics.default.scaledFont(for: UIFont.systemFont(ofSize: 11, weight: .medium))
        badgeLabel.adjustsFontForContentSizeCategory = true
        badgeLabel.textColor = .white
        badgeLabel.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        badgeLabel.textAlignment = .center
        badgeLabel.layer.cornerRadius = 10
        badgeLabel.layer.masksToBounds = true
        badgeLabel.isAccessibilityElement = false
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(badgeLabel)

        selectionBorder.isUserInteractionEnabled = false
        selectionBorder.backgroundColor = .clear
        selectionBorder.layer.cornerRadius = 12
        selectionBorder.layer.borderWidth = 3
        selectionBorder.layer.borderColor = tintColor.cgColor
        selectionBorder.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(selectionBorder)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            badgeLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 8),
            badgeLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            badgeLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 20),
            badgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 34),
            selectionBorder.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            selectionBorder.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            selectionBorder.topAnchor.constraint(equalTo: contentView.topAnchor),
            selectionBorder.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
    }

    private func load(_ page: IllustPageDescriptor, onRatio: @escaping (CGFloat) -> Void) {
        let request = ProgressiveImageRequest(
            idealWidth: bounds.width,
            aspectRatio: page.estimatedAspectRatio,
            displayScale: traitCollection.displayScale,
            expiration: DefaultCacheExpiration.illustDetail,
            priority: ImageRequestPriority.visible
        )
        let fallbacks = UserSettingStore.shared.userSetting.progressiveQualityFallback ? page.previewFallbackURLs : []
        loadTask = Task { [weak self] in
            let cached = await ImageCacheLookup.shared.firstCachedURL(targetURL: page.previewURL, fallbackURLs: fallbacks)
            guard !Task.isCancelled else { return }
            var candidates = ([page.previewURL] + fallbacks)[...]
            if self?.imageView.image == nil, let cached, let position = candidates.firstIndex(of: cached),
               let url = URL(string: cached), let image = await request.load(url) {
                guard !Task.isCancelled else { return }
                self?.apply(image, onRatio: onRatio)
                candidates = candidates[..<position]
            }
            for candidate in candidates {
                guard !Task.isCancelled else { return }
                guard !candidate.isEmpty, let url = URL(string: candidate) else { continue }
                let image = await request.load(url) { [weak self] progress in
                    guard self?.registeredIndex == page.index else { return }
                    self?.showProgress(progress)
                }
                guard !Task.isCancelled else { return }
                self?.clearProgress()
                if let image {
                    self?.apply(image, onRatio: onRatio)
                    return
                }
            }
        }
    }

    private func apply(_ image: UIImage, onRatio: (CGFloat) -> Void) {
        guard let registeredIndex, image.size.width > 0, image.size.height > 0 else { return }
        imageView.image = image
        registeredSources?.record(image, for: registeredIndex)
        onRatio(image.size.width / image.size.height)
    }

    private func showProgress(_ progress: Double?) {
        let percent = progress.map { Int(min(1, max(0, $0)) * 100) }
        guard progressView == nil || percent != displayedPercent else { return }
        displayedPercent = percent
        let configuration = UIHostingConfiguration {
            ImageLoadProgressRing(progress: progress).environment(ThemeManager.shared)
        }.margins(.all, 0)
        if let progressView {
            progressView.configuration = configuration
            return
        }
        let ring = configuration.makeContentView()
        ring.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(ring)
        NSLayoutConstraint.activate([
            ring.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            ring.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8)
        ])
        progressView = ring
    }

    private func clearProgress() {
        progressView?.removeFromSuperview()
        progressView = nil
        displayedPercent = nil
    }
}
#endif
