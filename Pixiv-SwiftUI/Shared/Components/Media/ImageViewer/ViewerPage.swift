#if os(iOS)
import UIKit

struct ViewerPage {
    let index: Int
    let imageURL: String
    let fallbackURLs: [String]
    let aspectRatio: CGFloat
}
#endif
