import Foundation

struct FeedDemand {
    nonisolated enum Proximity: Equatable, Sendable {
        case away, approaching, visible

        init(distance: CGFloat, height: CGFloat) {
            if height <= 0 || distance > height * 0.6 {
                self = .away
            } else {
                self = distance > 0 ? .approaching : .visible
            }
        }
    }

    private var previous: AnyHashable?
    private var remaining = 2
    private var generation: UInt?

    mutating func update(generation: UInt, proximity: Proximity) {
        if self.generation != generation {
            self.generation = generation
            previous = nil
            remaining = 2
        } else if proximity == .away {
            remaining = 2
        }
    }

    func needsButton(for cursor: AnyHashable?) -> Bool {
        cursor != nil && (remaining == 0 || previous == cursor)
    }

    mutating func take(_ cursor: AnyHashable?, manual: Bool) -> Bool {
        if manual {
            remaining = 2
        } else if cursor == nil || needsButton(for: cursor) {
            return false
        }
        previous = cursor
        remaining -= 1
        return true
    }
}
