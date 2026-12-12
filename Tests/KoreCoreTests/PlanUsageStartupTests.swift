import Foundation
import Testing

@testable import KoreCore

@Suite("usage startup is bounded")
struct PlanUsageStartupTests {
    private struct DeafCLI {
        let folder: URL
        let executable: URL
        let started: URL
    }

    private func standIn() throws -> DeafCLI {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("usage-startup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let executable = folder.appendingPathComponent("fake-cli")
        let started = folder.appendingPathComponent("started")
        let script = """
            #!/bin/sh
            echo $$ > '\(started.path).spawned'
            while IFS= read -r line; do
              case "$line" in
                *'"initialize"'*) echo $$ > '\(started.path)'; sleep 8; exit 0 ;;
              esac
            done
            """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return DeafCLI(folder: folder, executable: executable, started: started)
    }

    private func started(_ cli: DeafCLI, while reading: Task<PlanReading, Error>) async -> pid_t? {
        let ended = Flag()
        Task {
            _ = try? await reading.value
            ended.set()
        }
        while true {
            if let text = try? String(contentsOf: cli.started, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            if ended.value { return nil }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        func set() { lock.withLock { on = true } }
        var value: Bool { lock.withLock { on } }
    }

    private func gone(_ pid: pid_t) async -> Bool {
        let until = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < until {
            if kill(pid, 0) != 0 { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func read(_ provider: String, _ cli: DeafCLI, timeout: Duration) async throws -> PlanReading {
        switch provider {
        case "claude": try await PlanUsage.claude(executable: cli.executable, timeout: timeout)
        default: try await PlanUsage.codex(executable: cli.executable, timeout: timeout)
        }
    }

    @Test(arguments: ["claude", "codex"])
    func cancellingDuringInitializeEndsTheChild(_ provider: String) async throws {
        _ = await CLIExecutable.environment()
        let cli = try standIn()
        defer { try? FileManager.default.removeItem(at: cli.folder) }
        let task = Task { try await read(provider, cli, timeout: .seconds(60)) }
        defer { task.cancel() }
        let pid = try #require(await started(cli, while: task))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("a cancelled usage read completed")
        } catch is PlanUsage.ReadTimedOut {
            Issue.record("the cancel didn't end the read: its deadline did")
        } catch {}
        #expect(await gone(pid))
    }

    @Test(arguments: ["claude", "codex"])
    func theDeadlineIncludesInitializeAndEndsTheChild(_ provider: String) async throws {
        _ = await CLIExecutable.environment()
        let cli = try standIn()
        defer { try? FileManager.default.removeItem(at: cli.folder) }
        let task = Task { try await read(provider, cli, timeout: .seconds(2)) }
        defer { task.cancel() }
        _ = await started(cli, while: task)
        do {
            _ = try await task.value
            Issue.record("a deaf initialize should time out")
        } catch is PlanUsage.ReadTimedOut {
        } catch {
            Issue.record("expected a usage timeout, got \(error)")
        }
        let spawned = (try? String(contentsOf: URL(fileURLWithPath: cli.started.path + ".spawned"), encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if let spawned { #expect(await gone(spawned)) }
    }
}
