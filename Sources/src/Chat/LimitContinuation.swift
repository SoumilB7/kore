import Foundation
import KoreCore

@MainActor
final class LimitContinuation {
    package struct Pending: Equatable {
        package let turn: String
        package var at: Date
    }

    package private(set) var pending: Pending? {
        didSet { if pending != oldValue { changed(pending) } }
    }

    package var read: () async -> PlanReading? = { nil }
    package var send: () -> Void = {}
    package var changed: (Pending?) -> Void = { _ in }

    package static let recheck: TimeInterval = 30 * 60
    static let recheckCap: TimeInterval = 4 * 60 * 60
    package static let retry: TimeInterval = 60
    package static let retries = 3

    private let clock: any AwakeClock
    private var timer: AwakeTimer?
    private var attempt = 0
    private var rechecks = 0
    private var generation = 0

    package init(clock: any AwakeClock) {
        self.clock = clock
    }

    package func schedule(turn: String, at: Date?) {
        generation &+= 1
        attempt = 0
        rechecks = 0
        timer = nil
        guard let at else {
            pending = nil
            let generation = generation
            Task {
                let reading = await read()
                guard generation == self.generation,
                    case .limited(let until?) = reading?.limits?.blocked(now: clock.now)
                else { return }
                arm(Pending(turn: turn, at: until))
            }
            return
        }
        arm(Pending(turn: turn, at: at))
    }

    package func cancel() {
        generation &+= 1
        timer = nil
        pending = nil
    }

    private func arm(_ next: Pending) {
        pending = next
        let generation = generation
        timer = clock.at(next.at) { [weak self] in
            guard let self, generation == self.generation else { return }
            Task { await self.due() }
        }
    }

    package func due() async {
        guard let current = pending else { return }
        let generation = generation
        let reading = await read()
        guard generation == self.generation, pending == current else { return }
        let now = clock.now
        switch reading?.limits?.blocked(now: now) {
        case .limited(let until):
            var next = current
            if let until, until > now {
                next.at = until
                rechecks = 0
            } else {
                next.at = now.addingTimeInterval(min(Self.recheck * pow(2, Double(rechecks)), Self.recheckCap))
                rechecks += 1
            }
            attempt = 0
            arm(next)
        case nil where attempt < Self.retries:
            attempt += 1
            var next = current
            next.at = now.addingTimeInterval(Self.retry)
            arm(next)
        default:
            self.generation &+= 1
            timer = nil
            pending = nil
            send()
        }
    }
}
