import Foundation
import Tailnet

package final class TailscaleBesideWatch: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.kore.host.tailscale-beside", qos: .utility)
    private let installed: @Sendable () -> (TailnetChooser.Installed, (any Tailnet)?)
    private let back: @Sendable () -> Void
    private let after: @Sendable (Int) -> TimeInterval
    private let appears: @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)?
    private var bus: Task<Void, Never>?
    private var unwatch: (@Sendable () -> Void)?
    private var looks = 0
    private var done = false

    package static func wait(_ n: Int) -> TimeInterval { n < 6 ? 30 : 300 }

    package init(
        installed: @escaping @Sendable () -> (TailnetChooser.Installed, (any Tailnet)?), after: @escaping @Sendable (Int) -> TimeInterval = TailscaleBesideWatch.wait,
        appears: @escaping @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)? = { _ in nil },
        back: @escaping @Sendable () -> Void
    ) {
        (self.installed, self.after, self.appears, self.back) = (installed, after, appears, back)
    }

    static let quickLooks: [TimeInterval] = [0, 1, 2, 5]

    package func start(_ local: (any Tailnet)?) {
        queue.async { [weak self] in
            guard let self else { return }
            self.unwatch = self.appears { [weak self] in self?.appeared() }
            self.listen(local)
        }
    }

    package func stop() {
        queue.sync {
            done = true
            bus?.cancel()
            bus = nil
            unwatch?()
            unwatch = nil
        }
    }

    private func appeared() {
        for wait in Self.quickLooks {
            let counting = HostNet.counting
            let counted = wait == 0
            if counted { counting(true) }
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.lookNow(quick: true)
                if counted { DispatchQueue.main.async { counting(false) } }
            }
        }
    }

    package func look() {
        queue.async { self.lookNow(quick: false) }
    }

    private func lookNow(quick: Bool) {
        guard !done else { return }
        let (found, local) = installed()
        guard TailnetChooser.chooseBeside(found) != .installed else {
            done = true
            bus?.cancel()
            bus = nil
            unwatch?()
            unwatch = nil
            back()
            return
        }
        if quick {
            if let local, bus == nil { listen(local) }
            return
        }
        listen(local)
    }

    private func listen(_ local: (any Tailnet)?) {
        guard !done else { return }
        bus?.cancel()
        bus = nil
        guard let local else { return later() }
        let events = local.events()
        bus = Task { [weak self] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                if case .state(let backend) = event, TailnetChooser.chooseBeside(.state(backend)) == .installed { return self.look() }
            }
            guard let self, !Task.isCancelled else { return }
            self.queue.async { self.later() }
        }
    }

    private func later() {
        guard !done else { return }
        looks += 1
        queue.asyncAfter(deadline: .now() + after(looks)) { [weak self] in self?.look() }
    }
}
