import Foundation

package struct SyncGather: Sendable, Equatable {
    package static let steps: [TimeInterval] = [0.3, 2, 5]

    package let steps: [TimeInterval]
    package private(set) var level = 0
    private(set) var lastSent: TimeInterval?

    package init(steps: [TimeInterval] = SyncGather.steps) {
        precondition(!steps.isEmpty)
        self.steps = steps
    }

    package var quiet: TimeInterval { steps[0] }

    package var current: TimeInterval { steps[level] }

    package mutating func delay(at now: TimeInterval) -> TimeInterval {
        if let lastSent {
            let gap = now - lastSent
            level = gap < steps[level] ? min(level + 1, steps.count - 1) : 0
        }
        return steps[level]
    }

    package mutating func sent(at now: TimeInterval) { lastSent = now }
}

package enum SyncClock {
    package static func now() -> TimeInterval { TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
}
