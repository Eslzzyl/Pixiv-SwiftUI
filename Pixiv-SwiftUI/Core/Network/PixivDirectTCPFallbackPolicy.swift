import Foundation

struct PixivDirectTCPFallbackPolicy {
    enum Choice: Equatable {
        case http3
        case probe
        case tcp
    }

    private enum State {
        case failedOnce
        case waiting(ContinuousClock.Instant)
        case probing
    }

    private var states: [String: State] = [:]

    mutating func choose(for origin: String, now: ContinuousClock.Instant = .now) -> Choice {
        switch states[origin] {
        case .probing:
            return .tcp
        case let .waiting(until):
            guard now >= until else { return .tcp }
            states[origin] = .probing
            return .probe
        case .failedOnce, nil:
            return .http3
        }
    }

    mutating func record(
        _ choice: Choice,
        for origin: String,
        success: Bool?,
        now: ContinuousClock.Instant = .now
    ) {
        switch choice {
        case .tcp:
            if success == false, case .waiting = states[origin] { states[origin] = nil }
        case .probe:
            guard case .probing = states[origin] else { return }
            switch success {
            case true: states[origin] = nil
            case false: states[origin] = .waiting(now + .seconds(30))
            case nil: states[origin] = .waiting(now)
            }
        case .http3:
            guard let success else { return }
            switch states[origin] {
            case .probing, .waiting: return
            case .failedOnce: states[origin] = success ? nil : .waiting(now + .seconds(30))
            case nil: states[origin] = success ? nil : .failedOnce
            }
        }
    }
}
