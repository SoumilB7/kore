import Foundation
import Synchronization
import Testing

@testable import KoreHost

/// 0.3.10b U5: a restart from inside kore-host's own systemd unit.
@Suite("box restart from its unit", .serialized)
@MainActor
struct HostUpdateByExitTests {
    /// U5 the plan's way: from inside its systemd unit (the daemon's own update or upgrade) the unit
    /// is written and reloaded, never restarted from within, and the daemon told to exit:
    /// `Restart=always` brings the new one 2 s later. Run by a person, it restarts as before.
    @Test func anUpdateFromInsideTheUnitHasTheDaemonExit() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        let home = rig.root.appendingPathComponent("home")
        let unit = HostService.unitFile(home: home)
        try FileManager.default.createDirectory(at: unit.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[Service]\nExecStart=/opt/kore-host run\nRestart=on-failure\n".utf8).write(to: unit)
        let lock = try HostLock(rig.paths.lock)
        defer { lock.release() }
        try Data("4242\n".utf8).write(to: rig.paths.pid)
        let ran = Mutex<[[String]]>([])
        let run: HostRunner = { args in
            ran.withLock { $0.append(args) }
            return args.starts(with: ["loginctl", "show-user"]) ? HostRan(status: 0, output: "yes\n") : HostRan(status: 0)
        }
        let told = Mutex<[pid_t]>([])
        let said = HostUpdate.restart(
            paths: rig.paths, home: home, executable: "/opt/kore-host", user: "u", run: run, environment: ["INVOCATION_ID": "1"],
            signal: { pid in told.withLock { $0.append(pid) }; return true })
        let systemctl = ran.withLock { $0 }.filter { $0.first == "systemctl" }.map { $0.dropFirst(2).joined(separator: " ") }
        #expect(!systemctl.contains("restart kore-host.service"), "\(systemctl)")
        #expect(systemctl.suffix(2) == ["daemon-reload", "enable kore-host.service"])
        #expect(try String(contentsOf: unit, encoding: .utf8).contains("Restart=always"))
        #expect(told.withLock { $0 } == [4242])
        #expect(FileManager.default.fileExists(atPath: rig.paths.restarting.path), "its links aren't told it's coming back")
        #expect(said.hasSuffix("kore-host restarts on the new one (its service starts it again)"))
        // A person's `kore-host update` (no INVOCATION_ID): restarted as before, nothing signalled.
        ran.withLock { $0 = [] }
        _ = HostUpdate.restart(paths: rig.paths, home: home, executable: "/opt/kore-host", user: "u", run: run, environment: [:], signal: { _ in Issue.record("signalled"); return true })
        #expect(ran.withLock { $0 }.contains { $0.suffix(2) == ["restart", "kore-host.service"] })
    }
}
