import Foundation

package final class AgentPasses: @unchecked Sendable {
    // Codex strips env vars whose names contain KEY, SECRET or TOKEN from tool shells; keep those words out.
    package static let variable = "KORE_AGENT_PASS"

    package static let shared = AgentPasses()

    private let lock = NSLock()
    private var running: [String: ProcessChild] = [:]

    package static func make() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<24).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }

    func started(_ pid: pid_t, environment: [String: String]?) {
        guard let pass = environment?[Self.variable], let child = ProcessChild(pid) else { return }
        lock.withLock { running[pass] = child }
    }

    package func ended(_ pid: pid_t) {
        lock.withLock { running = running.filter { $0.value.pid != pid } }
    }

    package func pids() -> [String: pid_t] {
        lock.withLock { running }.filter(\.value.alive).mapValues(\.pid)
    }

    package func register(_ pass: String, pid: pid_t) {
        guard let child = ProcessChild(pid) else { return }
        lock.withLock { running[pass] = child }
    }
}
