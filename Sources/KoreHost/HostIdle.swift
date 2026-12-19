import Foundation
import src

struct TakenSends {
    private var keys: [String] = []

    func has(_ key: String) -> Bool { keys.contains(key) }

    mutating func add(_ key: String) {
        keys.append(key)
        if keys.count > 256 { keys.removeFirst() }
    }
}

extension HostDaemon {
    func wakeForHeld(_ hc: HostChat, at: Date) {
        let wake = DispatchWorkItem { [weak self, weak hc] in
            MainActor.assumeIsolated {
                guard let self, let hc else { return }
                self.heldWakes[hc.id] = nil
                guard self.chats.contains(where: { $0 === hc }), let chat = self.live(hc), let first = chat.heldSends.first else { return }
                chat.sendHeldNow(first.id)
                self.armIdle(hc)
            }
        }
        heldWakes.removeValue(forKey: hc.id)?.cancel()
        heldWakes[hc.id] = wake
        Self.heldWakeAfter(max(1, at.timeIntervalSinceNow + 1), wake)
    }

    static var heldWakeAfter: @MainActor (TimeInterval, DispatchWorkItem) -> Void = { delay, wake in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: wake)
    }

    func armIdle(_ hc: HostChat) {
        idleStops.removeValue(forKey: hc.id)?.cancel()
        guard hc.cliRunning, hc.idle else { return }
        let stop = DispatchWorkItem { [weak self, weak hc] in
            MainActor.assumeIsolated {
                guard let self, let hc, hc.idle else { return }
                self.sleep(hc)
            }
        }
        idleStops[hc.id] = stop
        DispatchQueue.main.asyncAfter(deadline: .now() + idleAfter, execute: stop)
    }
}
