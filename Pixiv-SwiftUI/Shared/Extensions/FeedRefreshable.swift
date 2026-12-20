import SwiftUI

extension View {
    func feedRefreshable(_ refresh: @escaping @MainActor @Sendable () async -> Void) -> some View {
        modifier(FeedRefreshModifier(refresh: refresh))
    }
}

@MainActor
final class FeedRefreshController {
    private var task: Task<Void, Never>?

    func run(_ action: @escaping @MainActor @Sendable () async -> Void) async {
        if let task {
            await task.value
            return
        }
        let request = Task { await action() }
        task = request
        await request.value
        task = nil
    }
}

private struct FeedRefreshModifier: ViewModifier {
    let refresh: @MainActor @Sendable () async -> Void
    @State private var controller = FeedRefreshController()
    @State private var completion = 0

    func body(content: Content) -> some View {
        let scroll = content.refreshable { @MainActor in
            await controller.run(refresh)
            completion &+= 1
        }
        #if os(iOS)
        if #available(iOS 18, *) {
            scroll.modifier(RefreshPositionRecovery(completion: completion))
        } else {
            scroll
        }
        #else
        scroll
        #endif
    }
}

#if os(iOS)
@available(iOS 18, *)
private struct RefreshPositionRecovery: ViewModifier {
    let completion: Int
    @State private var position = ScrollPosition()
    @State private var overscrolled = false
    @State private var interacting = false
    @State private var recovery: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top < -2
            } action: { _, value in
                overscrolled = value
            }
            .onScrollPhaseChange { _, phase in
                interacting = phase != .idle && phase != .animating
                if interacting { recovery?.cancel() }
            }
            .onChange(of: completion) {
                recovery?.cancel()
                recovery = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled, !interacting, overscrolled else { return }
                    withAnimation(.easeOut(duration: 0.22)) { position.scrollTo(edge: .top) }
                }
            }
            .onDisappear { recovery?.cancel() }
    }
}
#endif
