import SwiftUI

@MainActor
enum ResponsiveGrid {
    static func columnCount(for containerWidth: CGFloat, userSetting: UserSetting? = nil,
                            spacing: CGFloat = 12) -> Int {
        if let setting = userSetting, setting.gridColumnMode == 1 {
            switch containerWidth {
            case ..<600: return max(setting.compactGridColumnCount, 1)
            case ..<1_000: return max(setting.standardGridColumnCount, 1)
            default: return max(setting.wideGridColumnCount, 1)
            }
        }
        let maximum: Int
        switch containerWidth {
        case ..<600: maximum = 3
        case ..<1_200: maximum = 4
        default: maximum = 5
        }
        let count = Int((containerWidth + spacing) / (144 + spacing))
        return min(max(count, 1), maximum)
    }
}
