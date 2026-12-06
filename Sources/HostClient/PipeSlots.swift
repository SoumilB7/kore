import Foundation
import LinkProtocol

/// This Mac's copies over a box's pipes, at most `LinkPipe.perDevice` at once per box (its own
/// cap: two, 0.3.11's included). One more waits here, in turn, and starts by itself as a slot
/// frees, rather than being refused by the box and failing (2026-12-05: six chats pasted at once,
/// three failed). Its place is told as it changes: "Waiting · 2 copies ahead".
@MainActor
package final class PipeSlots {
    package static let shared = PipeSlots()

    package let perBox: Int
    private var held: [String: Int] = [:]
    private var queued: [String: [(id: UUID, place: (Int) -> Void, wake: CheckedContinuation<Bool, Never>)]] = [:]

    package init(perBox: Int = LinkPipe.perDevice) { self.perBox = perBox }

    /// Copies running with `box` now, and waiting.
    package func running(_ box: String) -> Int { held[box] ?? 0 }
    package func waiting(_ box: String) -> Int { queued[box]?.count ?? 0 }

    /// A slot with `box`: at once while one is free, else in turn. `place` hears how many are
    /// ahead (running ones and earlier waiters) each time it changes. False: cancelled first.
    package func take(_ box: String, place: @escaping (Int) -> Void = { _ in }) async -> Bool {
        if (held[box] ?? 0) < perBox, (queued[box] ?? []).isEmpty {
            held[box, default: 0] += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { wake in
                queued[box, default: []].append((id, place, wake))
                tell(box)
            }
        } onCancel: {
            Task { @MainActor in self.drop(box, id) }
        }
    }

    /// Its slot back: the first waiting takes it.
    package func give(_ box: String) {
        held[box] = max(0, (held[box] ?? 0) - 1)
        guard var line = queued[box], !line.isEmpty else { return }
        let next = line.removeFirst()
        queued[box] = line.isEmpty ? nil : line
        held[box, default: 0] += 1
        next.wake.resume(returning: true)
        tell(box)
    }

    /// Runs `work` in a slot with `box` (given back after, however it ends); nil: cancelled while
    /// it waited.
    package func within<T>(_ box: String, place: @escaping (Int) -> Void = { _ in }, _ work: () async -> T) async -> T? {
        guard await take(box, place: place) else { return nil }
        defer { give(box) }
        return await work()
    }

    private func drop(_ box: String, _ id: UUID) {
        guard var line = queued[box], let at = line.firstIndex(where: { $0.id == id }) else { return }
        let gone = line.remove(at: at)
        queued[box] = line.isEmpty ? nil : line
        gone.wake.resume(returning: false)
        tell(box)
    }

    private func tell(_ box: String) {
        let running = held[box] ?? 0
        for (at, waiter) in (queued[box] ?? []).enumerated() { waiter.place(running + at) }
    }

    /// The row's words for a copy waiting with `count` copies before it.
    package static func waitingLine(_ count: Int) -> String { "Waiting · " + ahead(count) }
    /// "1 copy ahead", "2 copies ahead".
    package static func ahead(_ count: Int) -> String { "\(count) \(count == 1 ? "copy" : "copies") ahead" }
    /// The slot key for box `from`'s pipes into box `to`: `to` counts each device's pipes on its
    /// own, so a box-to-box send waits on the sender's two there, not this Mac's.
    package static func between(_ from: String, _ to: String) -> String { to + " from " + from }
}
