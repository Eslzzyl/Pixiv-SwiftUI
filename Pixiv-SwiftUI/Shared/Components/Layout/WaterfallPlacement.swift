import Foundation
import Combine

final class WaterfallPlacement<ID: Hashable>: ObservableObject {
    struct Slot: Identifiable {
        let id: ID
        let offset: Int
    }

    private var columns: [[Slot]] = []
    private var membership: [Int] = []
    private var ratios: [CGFloat] = []
    private var heights: [CGFloat] = []
    private var overhead: CGFloat = 0
    private var revision: UInt?

    func arrange<Data: RandomAccessCollection>(
        _ data: Data, columns count: Int, overhead: CGFloat,
        revision: UInt?, aspectRatio: ((Data.Element) -> CGFloat)?
    ) -> [[Slot]] where Data.Element: Identifiable, Data.Element.ID == ID {
        guard count > 0 else { return [] }
        let previous = membership.count
        let reset = columns.count != count || data.count < previous || self.revision != revision
        self.revision = revision
        var start = reset ? 0 : previous
        if !reset && (revision == nil || overhead != self.overhead) {
            var offsets = Array(repeating: 0, count: count)
            for (index, item) in data.prefix(previous).enumerated() {
                let column = membership[index]
                guard columns[column][offsets[column]].id == item.id else {
                    start = 0
                    break
                }
                offsets[column] += 1
                let height = normalizedHeight(aspectRatio?(item))
                heights[column] += (height - ratios[index]) + (overhead - self.overhead)
                ratios[index] = height
            }
        }
        self.overhead = overhead
        if start == 0 {
            columns = Array(repeating: [], count: count)
            heights = Array(repeating: 0, count: count)
            membership.removeAll(keepingCapacity: true)
            ratios.removeAll(keepingCapacity: true)
        }
        for (offset, item) in data.dropFirst(start).enumerated() {
            let index = start + offset
            let column = aspectRatio == nil ? index % count : shortestColumn()
            let height = normalizedHeight(aspectRatio?(item))
            columns[column].append(Slot(id: item.id, offset: index))
            heights[column] += height + overhead
            membership.append(column)
            ratios.append(height)
        }
        return columns
    }

    private func normalizedHeight(_ ratio: CGFloat?) -> CGFloat {
        guard let ratio, ratio.isFinite, ratio > 0 else { return 1 }
        return 1 / ratio
    }

    private func shortestColumn() -> Int {
        var result = 0
        for index in heights.indices.dropFirst() where heights[index] < heights[result] { result = index }
        return result
    }
}
