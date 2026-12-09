import Foundation

@MainActor
final class DrainCue {
    private var held = false
    private var queued = false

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

    func said() { held = false }
}
