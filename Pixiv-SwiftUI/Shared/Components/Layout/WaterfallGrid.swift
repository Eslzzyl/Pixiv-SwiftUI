import SwiftUI

struct WaterfallGrid<Data, Content>: View where Data: RandomAccessCollection, Data.Element: Identifiable, Content: View {
    private let data: Data
    private let metrics: GridMetrics
    private let aspectRatio: ((Data.Element) -> CGFloat)?
    private let isLazy: Bool
    private let revision: UInt?
    private let content: (Data.Element, CGFloat, Int) -> Content
    @StateObject private var placement = WaterfallPlacement<Data.Element.ID>()
    @ScaledMetric(relativeTo: .caption) private var metadataHeight: CGFloat = 48

    init(data: Data, columnCount: Int, spacing: CGFloat = 12, width: CGFloat?,
         aspectRatio: ((Data.Element) -> CGFloat)? = nil, isLazy: Bool = true,
         @ViewBuilder content: @escaping (Data.Element, CGFloat) -> Content) {
        self.init(data: data, metrics: GridMetrics(contentWidth: width ?? 0, columns: columnCount, spacing: spacing),
                  aspectRatio: aspectRatio, isLazy: isLazy, revision: nil) { item, width, _ in
            content(item, width)
        }
    }

    init(data: Data, metrics: GridMetrics, aspectRatio: ((Data.Element) -> CGFloat)?, isLazy: Bool = true,
         revision: UInt? = nil, @ViewBuilder content: @escaping (Data.Element, CGFloat, Int) -> Content) {
        self.data = data
        self.metrics = metrics
        self.aspectRatio = aspectRatio
        self.isLazy = isLazy
        self.revision = revision
        self.content = content
    }

    var body: some View {
        if metrics.columnWidth > 0 {
            let columns = placement.arrange(
                data, columns: metrics.columnCount, overhead: (metadataHeight + metrics.spacing) / metrics.columnWidth,
                revision: revision, aspectRatio: aspectRatio
            )
            HStack(alignment: .top, spacing: metrics.spacing) {
                ForEach(0..<columns.count, id: \.self) { index in
                    Group {
                        if isLazy {
                            LazyVStack(spacing: metrics.spacing) { rows(columns[index]) }
                        } else {
                            VStack(spacing: metrics.spacing) { rows(columns[index]) }
                        }
                    }
                    .frame(width: metrics.columnWidth)
                }
            }
            .frame(width: metrics.contentWidth, alignment: .top)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    private func rows(_ slots: [WaterfallPlacement<Data.Element.ID>.Slot]) -> some View {
        ForEach(slots) { slot in
            let item = data[data.index(data.startIndex, offsetBy: slot.offset)]
            content(item, metrics.columnWidth, slot.offset)
        }
    }
}

private struct WaterfallPreviewItem: Identifiable {
    let id: Int
    let ratio: CGFloat
}

#Preview {
    WaterfallGrid(
        data: [WaterfallPreviewItem(id: 1, ratio: 1), WaterfallPreviewItem(id: 2, ratio: 0.5)],
        columnCount: 2,
        width: 320,
        aspectRatio: { $0.ratio }
    ) { item, width in
        RoundedRectangle(cornerRadius: 16)
            .fill(.blue.opacity(0.3))
            .frame(width: width, height: width / item.ratio)
    }
    .padding()
}
