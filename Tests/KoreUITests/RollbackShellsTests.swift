import Darwin
import Foundation
@testable import src
import Testing

@testable import KoreCore
@testable import KoreUI

/// A rollback cuts the turns that started a background shell: the shell ends before the CLI starts
/// again at the cut, not seconds after (it would go on into a history that no longer has it). The
/// real Claude backend over a scripted CLI whose launch starts a detached `sleep`, in a session of
/// its own as Claude's background shells are; its transcript under a scratch `CLAUDE_CONFIG_DIR`.
/// It sets `CLIExecutable.standIns`: under `HostOverrideTests`, never beside another suite that does.
extension HostOverrideTests {
@MainActor @Suite("a rollback ends what the cut turns started", .serialized)
struct RollbackShellsTests {
    /// Answers every control request; its first launch starts a background shell.
    private static let script = #"""
        #!/usr/bin/python3
        import json, os, subprocess, sys
        here = os.path.dirname(os.path.abspath(__file__))
        def log(name, line):
            with open(os.path.join(here, name), "a") as file: file.write(line + "\n")
        log("launches", " ".join(sys.argv[1:]))
        if "--resume-session-at" not in sys.argv:
            shell = subprocess.Popen(["/bin/sleep", "300"], start_new_session=True)
            log("shells", str(shell.pid))
        for line in iter(sys.stdin.readline, ""):
            message = json.loads(line)
            if message.get("type") != "control_request": continue
            reply = {"type": "control_response", "response": {"subtype": "success", "request_id": message["request_id"], "response": {}}}
            print(json.dumps(reply), flush=True)
        """#

    private static func lines(_ work: URL, _ name: String) -> [String] {
        ((try? String(contentsOf: work.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Running, not a zombie.
    private static func alive(_ pid: pid_t) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return !(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status == SZOMB)
    }

    @Test func aBackgroundShellEndsBeforeTheCLIStartsAgainAtTheCut() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("rollback-shells-\(UUID().uuidString.prefix(8))")
        let work = base.appendingPathComponent("work", isDirectory: true), config = base.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let before = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
        setenv("CLAUDE_CONFIG_DIR", config.path, 1)
        let session = UUID().uuidString.lowercased()
        var shell: pid_t?
        defer {
            if let before { setenv("CLAUDE_CONFIG_DIR", before, 1) } else { unsetenv("CLAUDE_CONFIG_DIR") }
            CLIExecutable.standIns.value = [:]
            RollbackPoints.forget(session)
            if let shell { kill(shell, SIGKILL) }
            try? FileManager.default.removeItem(at: base)
        }
        let fake = work.appendingPathComponent("fake-cli")
        try Self.script.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        CLIExecutable.standIns.value = ["claude": .init(executable: fake, environment: ["CLAUDE_CONFIG_DIR": config.path])]
        // Two turns; the rollback cuts the second.
        let entries: [[String: Any]] = [
            ["type": "user", "uuid": "u1", "parentUuid": NSNull(), "sessionId": session, "message": ["role": "user", "content": "first"]],
            ["type": "assistant", "uuid": "a1", "parentUuid": "u1", "sessionId": session,
             "message": ["id": "m1", "role": "assistant", "content": [["type": "text", "text": "one"]]]],
            ["type": "user", "uuid": "u2", "parentUuid": "a1", "sessionId": session, "message": ["role": "user", "content": "second"]],
            ["type": "assistant", "uuid": "a2", "parentUuid": "u2", "sessionId": session,
             "message": ["id": "m2", "role": "assistant", "content": [["type": "text", "text": "two"]]]],
        ]
        let dir = ClaudeHistory.projectDirectory(for: work)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = try entries.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\n"
        try text.write(to: dir.appendingPathComponent(session + ".jsonl"), atomically: true, encoding: .utf8)

        let past = SessionSummary(id: session, agent: .claude, title: "first", updated: .now)
        let backend = ClaudeBackend(BackendOptions(folder: work, resume: past, mode: "default"))
        try await backend.start()
        let end = ContinuousClock.now + .seconds(20)
        while Self.lines(work, "shells").isEmpty, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        let pid = try #require(Self.lines(work, "shells").first.flatMap { pid_t($0) })
        shell = pid
        #expect(Self.alive(pid), "the turn's background shell runs")

        _ = try await backend.rollback(message: "u2", text: "second")
        // Gone as the rollback returns: before the CLI starts again at the cut.
        #expect(!Self.alive(pid), "the cut turn's background shell outlived the rollback")
        try await backend.start()
        let relaunched = ContinuousClock.now + .seconds(20)
        while Self.lines(work, "launches").count < 2, ContinuousClock.now < relaunched { try await Task.sleep(for: .milliseconds(10)) }
        #expect(Self.lines(work, "launches").last?.contains("--resume-session-at a1") == true, "\(Self.lines(work, "launches"))")
        await backend.close()
    }
}
}
