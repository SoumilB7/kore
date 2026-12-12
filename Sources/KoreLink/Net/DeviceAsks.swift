import Foundation
import KoreUI

@MainActor
package final class DeviceAsks {
    package enum Answer: Equatable, Sendable { case allow, deny, timeout, gone }

    package final class Ask {
        package let info: DeviceCardInfo
        fileprivate let done: @MainActor (Answer) -> Void
        fileprivate var cancelTimer: (() -> Void)?
        fileprivate var answered = false

        fileprivate init(info: DeviceCardInfo, done: @escaping @MainActor (Answer) -> Void) {
            self.info = info
            self.done = done
        }
    }

    package static var wait: TimeInterval = 100

    package var present: @MainActor (DeviceCardInfo, @escaping @MainActor (Bool) -> Void) -> Void = { info, answer in
        LinkPanel.showDeviceCard(info) { allow in MainActor.assumeIsolated { answer(allow) } }
    }
    package var dismiss: @MainActor () -> Void = { LinkPanel.deviceStoppedWaiting() }
    package var schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void = { seconds, work in
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        return { item.cancel() }
    }

    private var line: [Ask] = []
    package private(set) var showing: Ask?

    package init() {}

    @discardableResult
    package func ask(_ info: DeviceCardInfo, done: @escaping @MainActor (Answer) -> Void) -> Ask {
        let ask = Ask(info: info, done: done)
        ask.cancelTimer = schedule(Self.wait) { [weak self, weak ask] in
            guard let self, let ask else { return }
            self.finish(ask, .timeout)
        }
        line.append(ask)
        showNext()
        return ask
    }

    package func cancel(_ ask: Ask) { finish(ask, .gone) }

    package func answer(_ allow: Bool) {
        guard let showing else { return }
        finish(showing, allow ? .allow : .deny, fromCard: true)
    }

    package var waiting: Int { line.count }

    private func showNext() {
        guard showing == nil, let next = line.first else { return }
        showing = next
        present(next.info) { [weak self, weak next] allow in
            guard let self, let next else { return }
            self.finish(next, allow ? .allow : .deny, fromCard: true)
        }
    }

    private func finish(_ ask: Ask, _ answer: Answer, fromCard: Bool = false) {
        guard !ask.answered else { return }
        ask.answered = true
        ask.cancelTimer?()
        ask.cancelTimer = nil
        line.removeAll { $0 === ask }
        if showing === ask {
            showing = nil
            if !fromCard { dismiss() }
        }
        ask.done(answer)
        showNext()
    }
}
