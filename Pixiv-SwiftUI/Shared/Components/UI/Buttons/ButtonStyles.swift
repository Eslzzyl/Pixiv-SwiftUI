import SwiftUI

private struct ThemeColorKey: EnvironmentKey {
    static let defaultValue: Color = Color(hex: 0x0096FA)
}

extension EnvironmentValues {
    var themeColor: Color {
        get { self[ThemeColorKey.self] }
        set { self[ThemeColorKey.self] = newValue }
    }
}

extension View {
    func themeColor(_ color: Color) -> some View {
        self.environment(\.themeColor, color)
    }
}

extension View {
    @ViewBuilder
    func adaptiveGlassButtonStyle(color: Color? = nil) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            if let color {
                self
                    .buttonStyle(.glassProminent)
                    .tint(color)
            } else {
                self.buttonStyle(.glass)
            }
        } else {
            self.buttonStyle(GlassButtonStyle(color: color))
        }
    }

    @ViewBuilder
    func adaptiveCircularGlassButtonStyle() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            self
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
        } else {
            self
                .buttonStyle(.plain)
                .background(.ultraThinMaterial, in: Circle())
        }
    }
}

#if os(iOS)
struct ViewerImageButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}
#else
typealias ViewerImageButtonStyle = PlainButtonStyle
#endif

struct GlassButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var color: Color?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(color?.contrastingTextColor ?? Color.primary)
            .contentShape(Capsule())
            .background {
                if #available(iOS 26.0, macOS 26.0, *) {
                    if let color = color {
                        Capsule()
                            .fill(color)
                            .glassEffect(in: .capsule)
                    } else {
                        Capsule()
                            .fill(.clear)
                            .glassEffect(in: .capsule)
                    }
                } else {
                    if let color = color {
                        Capsule()
                            .fill(color)
                            .shadow(color: color.opacity(0.3), radius: 4, x: 0, y: 2)
                    } else {
                        Capsule()
                            .fill(.ultraThinMaterial)
                            .shadow(color: .black.opacity(0.1), radius: 4, x: 0, y: 2)
                    }
                }
            }
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
            .opacity(isEnabled ? 1 : 0.45)
            .animation(.spring, value: configuration.isPressed)
    }
}
