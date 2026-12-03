import Foundation

/// A link's `drained` once its queue, having reached `HostSocket.lowWater`, is back under it by
/// any path. A writable event says it itself; a send whose own flush took the queue under (and
/// let its write watch go, once empty) has no event to say it, and a terminal paused for the link
/// would wait for some unrelated write.
@MainActor
final class DrainCue {
    private var held = false
    private var queued = false

    /// After a send, with the bytes still queued: once the queue was at `lowWater` and is under it
    /// again, `say` runs on the main queue's next turn (never inside the send, so what it sends
    /// next isn't sent from within one).
    func sent(backlog: Int, say: @escaping @MainActor () -> Void) {
        if backlog >= HostSocket.lowWater {
            held = true
            return
        }
        guard held, !queued else { return }
        held = false
        queued = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.queued = false
                say()
            }
        }
    }

    /// The link said `drained` itself.
    func said() { held = false }
}
