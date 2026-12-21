import SwiftUI

struct FeedFooter: View {
    let cursor: AnyHashable?
    let hasItems: Bool
    let isLoading: Bool
    let error: String?
    let generation: UInt
    let paused: Bool
    let pausedDescription: LocalizedStringKey?
    let load: @MainActor (Bool) async -> Void

    @Environment(\.scenePhase) private var phase
    @State private var proximity = FeedDemand.Proximity.away
    @State private var demand = FeedDemand()
    @State private var running = false
    @State private var appeared = false

    init(cursor: AnyHashable?, count: Int, isLoading: Bool, error: String? = nil, generation: UInt = 0,
         paused: Bool = false, pausedDescription: LocalizedStringKey? = nil,
         load: @escaping @MainActor (Bool) async -> Void) {
        self.cursor = cursor
        self.hasItems = count > 0
        self.isLoading = isLoading
        self.error = error
        self.generation = generation
        self.paused = paused
        self.pausedDescription = pausedDescription
        self.load = load
    }

    init<Cursor>(pager: FeedPagination<Cursor>, count: Int, pausedDescription: LocalizedStringKey? = nil,
                 load: @escaping @MainActor (Bool) async -> Void) {
        let cursor = pager.next
        let generation = pager.generation
        self.init(cursor: cursor, count: count, isLoading: pager.isLoading, error: pager.error?.localizedDescription,
                  generation: generation, paused: pager.isPaused, pausedDescription: pausedDescription) { manual in
            guard generation == pager.generation, cursor == pager.next else { return }
            await load(manual)
        }
    }

    private struct Input: Equatable {
        let cursor: AnyHashable?
        let generation: UInt
        let proximity: FeedDemand.Proximity
        let enabled: Bool
    }

    private var input: Input {
        Input(cursor: cursor, generation: generation, proximity: proximity,
              enabled: appeared && phase == .active && !isLoading && !running && !paused && error == nil)
    }

    var body: some View {
        VStack(spacing: 8) {
            if isLoading || running {
                ProgressView()
            } else if let error {
                Text(error).font(.caption).foregroundStyle(.secondary)
                Button("重试") { request(manual: true) }
            } else if cursor != nil {
                if paused || demand.needsButton(for: cursor) {
                    if paused, let pausedDescription {
                        Text("已连续跳过多页被屏蔽内容").font(.caption).foregroundStyle(.secondary)
                        Text(pausedDescription).font(.caption).foregroundStyle(.secondary)
                    }
                    Button("继续加载") { request(manual: true) }
                } else {
                    Color.clear.frame(height: 1)
                }
            } else if hasItems {
                Text("已经到底了").font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity, minHeight: 52)
        .onGeometryChange(for: FeedDemand.Proximity.self) { proxy in
            guard let bounds = proxy.bounds(of: .scrollView) else { return .away }
            return FeedDemand.Proximity(distance: -bounds.maxY, height: bounds.height)
        } action: { proximity = $0 }
        .onAppear { appeared = true }
        .onDisappear { appeared = false }
        .onChange(of: input, initial: true) { _, value in
            demand.update(generation: value.generation, proximity: value.proximity)
            if value.enabled && value.proximity != .away { request(manual: false) }
        }
    }

    private func request(manual: Bool) {
        guard !running, !isLoading, appeared, phase == .active, demand.take(cursor, manual: manual) else { return }
        running = true
        Task { @MainActor in
            defer { running = false }
            guard appeared, phase == .active else { return }
            await load(manual)
        }
    }
}

#Preview {
    ScrollView {
        FeedFooter(cursor: 1, count: 10, isLoading: false, paused: true) { _ in }
    }
}
