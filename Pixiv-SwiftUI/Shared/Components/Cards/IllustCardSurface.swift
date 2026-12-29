import SwiftUI

struct IllustCardSurface<Thumbnail: View, Status: View, Accessory: View>: View {
    let title: Text
    let author: String
    let columnWidth: CGFloat?
    let aspectRatio: CGFloat
    let pageCount: Int
    var isDeleted = false
    var isManga = false
    var isUgoira = false
    var isAI = false
    var shouldBlur = false
    @ViewBuilder let thumbnail: Thumbnail
    @ViewBuilder let thumbnailStatus: Status
    @ViewBuilder let accessory: Accessory

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                thumbnailImage

                VStack(spacing: 0) {
                    HStack(spacing: 4) {
                        if isDeleted {
                            Text("已删除")
                                .font(.caption2.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(.red, in: .rect(cornerRadius: 8))
                        }
                        if isManga { Text("漫画").badgeStyle() }
                        if isUgoira { Text("动图").badgeStyle() }
                        if isAI { Text("AI").badgeStyle() }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                    thumbnailStatus
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if pageCount > 1 {
                    Text("\(pageCount)")
                        .badgeStyle()
                        .padding(6)
                }
            }

            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    title
                        .font(.caption)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .multilineTextAlignment(.leading)
                        .foregroundColor(.primary)

                    Text(author)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer()
                accessory
            }
            .padding(8)
        }
        #if os(macOS)
        .background(Color(nsColor: .controlBackgroundColor))
        #else
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        #endif
        .frame(width: columnWidth)
        .cornerRadius(16)
        .overlay {
            if isDeleted { RoundedRectangle(cornerRadius: 16).stroke(.red, lineWidth: 2) }
        }
        .background(
            CardShadowView(
                cornerRadius: 16,
                shadowColor: .black.opacity(0.2),
                shadowRadius: 2,
                shadowOffset: CGSize(width: 0, height: 2)
            )
        )
    }

    @ViewBuilder
    private var thumbnailImage: some View {
        let image = thumbnail
            .frame(width: columnWidth, height: columnWidth.map { $0 / aspectRatio })
            .clipped()
        if shouldBlur {
            image.blur(radius: 20).clipped()
        } else {
            image
        }
    }
}

#Preview {
    IllustCardSurface(
        title: Text(verbatim: "Sample Artwork"), author: "Artist", columnWidth: 180,
        aspectRatio: 0.8, pageCount: 4, isManga: true
    ) {
        Rectangle().fill(Color.accentColor.gradient)
    } thumbnailStatus: {
        EmptyView()
    } accessory: {
        EmptyView()
    }
    .padding()
}
