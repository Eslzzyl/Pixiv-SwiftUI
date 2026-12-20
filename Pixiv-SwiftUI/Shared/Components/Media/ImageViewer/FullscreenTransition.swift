#if os(iOS)
import SwiftUI
import UIKit

@MainActor
final class IllustPageRegion {
    weak var view: UIView?
}

extension EnvironmentValues {
    @Entry var illustPageRegion: IllustPageRegion?
}

struct IllustPageRegionAnchor: UIViewRepresentable {
    @Environment(\.illustPageRegion) private var region

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        region?.view = view
    }
}

#Preview {
    IllustPageRegionAnchor()
}
#endif
