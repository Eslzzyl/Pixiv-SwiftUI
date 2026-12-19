#if os(iOS)
import UIKit

struct IllustPagesGeometry {
    static let spacing: CGFloat = 12
    private(set) var frames: [CGRect] = []
    private(set) var height: CGFloat = 0
    private var membership: [Int] = []
    private var items: [[Int]] = []

    mutating func arrange(width: CGFloat, columns: Int, ratios: [CGFloat], preservingThrough lastVisible: Int) {
        let count = max(1, columns)
        let gap = Self.spacing
        let itemWidth = max(1, (width - gap * CGFloat(count + 1)) / CGFloat(count))
        let preserve = count == items.count ? min(lastVisible + 1, membership.count) : 0
        items = Array(repeating: [], count: count)
        var heights = Array(repeating: gap, count: count)
        frames.removeAll(keepingCapacity: true)
        frames.reserveCapacity(ratios.count)
        membership.removeSubrange(preserve...)
        for (item, ratio) in ratios.enumerated() {
            let column: Int
            if item < preserve {
                column = membership[item]
            } else {
                column = heights.indices.min { heights[$0] < heights[$1] } ?? 0
                membership.append(column)
            }
            let frame = CGRect(
                x: gap + CGFloat(column) * (itemWidth + gap),
                y: heights[column],
                width: itemWidth,
                height: itemWidth / (ratio.isFinite && ratio > 0 ? ratio : 1)
            )
            frames.append(frame)
            items[column].append(item)
            heights[column] = frame.maxY + gap
        }
        height = heights.max() ?? 0
    }

    func visibleItems(in rect: CGRect, _ visit: (Int) -> Void) {
        for column in items {
            var lower = 0
            var upper = column.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if frames[column[middle]].maxY <= rect.minY {
                    lower = middle + 1
                } else {
                    upper = middle
                }
            }
            for item in column[lower...] {
                let frame = frames[item]
                if frame.minY >= rect.maxY { break }
                if frame.intersects(rect) { visit(item) }
            }
        }
    }

    func offset(for item: Int, viewport: CGRect, center: Bool) -> CGFloat {
        let frame = frames[item]
        let margin = Self.spacing
        if !center && frame.minY >= viewport.minY + margin && frame.maxY <= viewport.maxY - margin {
            return viewport.minY
        }
        let target = frame.height + 2 * margin > viewport.height
            ? frame.minY - margin : frame.midY - viewport.height / 2
        return max(0, min(target, height - viewport.height))
    }
}

final class IllustPagesWaterfallLayout: UICollectionViewLayout {
    var columns = 1 {
        didSet { if oldValue != columns { invalidateLayout() } }
    }
    private var ratios: [CGFloat] = []
    private var preparedWidth: CGFloat = 0
    private var lastVisible = -1
    private(set) var geometry = IllustPagesGeometry()

    func configure(_ pages: [IllustPageDescriptor]) {
        ratios = pages.map(\.estimatedAspectRatio)
        invalidateLayout()
    }

    func update(_ changes: [Int: CGFloat], preservingThrough item: Int) {
        var changed = false
        for (position, ratio) in changes where ratios[position] != ratio {
            ratios[position] = ratio
            changed = true
        }
        guard changed else { return }
        lastVisible = item
        preparedWidth = 0
        invalidateLayout()
    }

    override func prepare() {
        super.prepare()
        guard let width = collectionView?.bounds.width, width > 0,
              width != preparedWidth || columns != preparedColumns else { return }
        geometry.arrange(width: width, columns: columns, ratios: ratios, preservingThrough: lastVisible)
        preparedWidth = width
        preparedColumns = columns
        lastVisible = -1
    }

    private var preparedColumns = 0

    override var collectionViewContentSize: CGSize {
        CGSize(width: preparedWidth, height: geometry.height)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        var result: [UICollectionViewLayoutAttributes] = []
        geometry.visibleItems(in: rect) { item in
            result.append(attributes(for: IndexPath(item: item, section: 0)))
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard geometry.frames.indices.contains(indexPath.item) else { return nil }
        return attributes(for: indexPath)
    }

    private func attributes(for path: IndexPath) -> UICollectionViewLayoutAttributes {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: path)
        attributes.frame = geometry.frames[path.item]
        return attributes
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        preparedWidth != newBounds.width
    }
}
#endif
