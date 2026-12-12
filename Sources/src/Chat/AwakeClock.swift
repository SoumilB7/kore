import Foundation

@MainActor
package protocol AwakeClock: AnyObject {
    var now: Date { get }
    func at(_ date: Date, _ action: @escaping @MainActor () -> Void) -> AwakeTimer
}

package final class AwakeTimer: Sendable {
    private let cancel: @Sendable () -> Void

    package init(cancel: @escaping @Sendable () -> Void) { self.cancel = cancel }

    deinit { cancel() }
}

package final class SystemClock: AwakeClock {
    package init() {}

    package var now: Date { Date() }

    package func at(_ date: Date, _ action: @escaping @MainActor () -> Void) -> AwakeTimer {
        let task = Task { @MainActor in
            let wait = max(0, date.timeIntervalSinceNow)
            try? await Task.sleep(for: .milliseconds(Int(min(wait, 365 * 86_400) * 1000)))
            guard !Task.isCancelled else { return }
            action()
        }
        return AwakeTimer { task.cancel() }
    }
}
