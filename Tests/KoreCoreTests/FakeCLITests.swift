import Foundation
import Testing

@testable import KoreCore

@Suite("the fake CLI plays recorded sessions", .serialized)
struct FakeCLITests {
    private static let fake: URL? = {
        let url = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("kore-fake-cli")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }()

    private final class Marker {}

    private static let cassettes = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/cassettes")

    private func standIn(_ cli: String, _ cassette: String) throws -> URL {
        let fake = try #require(Self.fake, "kore-fake-cli isn't built beside the tests")
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("fake-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        CLIExecutable.standIns.value = [
            cli: .init(
                executable: fake,
                environment: [
                    "KORE_FAKE_AS": cli, "KORE_FAKE_CASSETTE": Self.cassettes.appendingPathComponent(cassette).path,
                    "KORE_FAKE_CLAIMS": work.appendingPathComponent(".claims").path,
                ])
        ]
        return work
    }

    private func done(_ work: URL) {
        CLIExecutable.standIns.value = [:]
        try? FileManager.default.removeItem(at: work)
    }

    @Test func playsACodexCommandTurn() async throws {
        let work = try standIn("codex", "codex-command-turn.jsonl")
        defer { done(work) }
        let session = try await CodexSession.start(.init(cwd: work, model: "gpt-6-luna", permissions: .fullAccess))
        try await session.send("Run the shell command: echo hi. Then reply: done.")
        var kinds: [String] = []
        for await event in session.events {
            switch event {
            case .turnStarted: kinds.append("turnStarted")
            case .itemCompleted(let item): kinds.append("\(item.type) \(item.text ?? "")")
            case .turnCompleted: kinds.append("turnCompleted")
            default: break
            }
            if case .turnCompleted = event { break }
        }
        await session.close()
        #expect(kinds == [
            "turnStarted", "userMessage ", "agentMessage I’ll run the requested command.", "commandExecution ", "agentMessage done.",
            "turnCompleted",
        ])
    }

    @Test func playsAClaudeToolTurn() async throws {
        let work = try standIn("claude", "claude-bash-turn.jsonl")
        defer { done(work) }
        let session = try await ClaudeSession.start(.init(cwd: work, model: "haiku"))
        try await session.send("Run the shell command echo hi with the Bash tool, then reply with just: done.")
        var kinds: [String] = []
        for await event in session.events {
            switch event {
            case .sessionStarted(let info): kinds.append("sessionStarted \(info.cwd == nil ? "" : "cwd")")
            case .assistant(_, let content, _, _):
                for block in content {
                    switch block {
                    case .text(let text): kinds.append("text \(text)")
                    case .toolUse(_, let name, _): kinds.append("tool \(name)")
                    default: break
                    }
                }
            case .user(let content, _, _):
                for case .toolResult(_, let output, let isError) in content { kinds.append("result \(output.string ?? "") \(isError)") }
            case .turnCompleted: kinds.append("turnCompleted")
            default: break
            }
            if case .turnCompleted = event { break }
        }
        await session.close()
        #expect(kinds == ["sessionStarted cwd", "tool Bash", "result hi false", "text done", "turnCompleted"])
    }

    // Codex applies a thread's model only with a turn or as the thread loads; unload and resume to switch.
    @Test func compactsOnTheModelTheChatMovedTo() async throws {
        let work = try standIn("codex", "codex-compact-fallback.jsonl")
        defer { done(work) }
        let session = try await CodexSession.start(.init(cwd: work, model: "gpt-6.1-sol"))
        #expect(await session.threadModel == "gpt-6.1-sol")
        await session.setModel("gpt-6-luna")
        await #expect(throws: CodexAppServer.Failure.self) { try await session.compact() }
        let rollout = try #require(await session.rolloutPath)
        FileManager.default.createFile(atPath: rollout, contents: Data())
        try await session.compact()
        #expect(await session.threadModel == "gpt-6-luna")
        var status: String?
        for await event in session.events {
            if case .turnCompleted(let result) = event {
                status = result.status
                break
            }
        }
        await session.close()
        #expect(status == "completed")
        let resume = CodexSession.reopenParams("t", model: "gpt-6-luna", .init(cwd: work), .askForApproval)
        #expect(resume["model"]?.string == "gpt-6-luna")
        #expect(resume["excludeTurns"]?.bool == true)
    }

    @Test func endsWithAReasonWhenKoreSendsSomethingElse() async throws {
        let work = try standIn("codex", "codex-command-turn.jsonl")
        defer { done(work) }
        let session = try await CodexSession.start(.init(cwd: work, model: "gpt-6-luna", permissions: .fullAccess))
        try? await session.send("A prompt the cassette never saw")
        var stderr = ""
        var status: Int32?
        for await event in session.events {
            if case .stderr(let text) = event { stderr += text }
            if case .exited(let s) = event { status = s }
        }
        #expect(status == 2)
        #expect(stderr.contains("A prompt the cassette never saw") && stderr.contains("the cassette expects"), "stderr: \(stderr), status: \(String(describing: status))")
    }
}
