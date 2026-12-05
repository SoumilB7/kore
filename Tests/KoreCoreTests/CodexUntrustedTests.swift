import Foundation
import Testing

@testable import KoreCore

/// A restricted folder (Kore's folder trust) keeps its own Codex config off on every thread Kore
/// opens there: the chat's start, resume and fork, the model switch's reopen and the title's
/// thread of its own. The file audit's re-check found the last two without it (M4).
@Suite("Codex threads in a restricted folder")
struct CodexUntrustedTests {
    /// An app-server that answers enough to open threads and title one, and logs each thread
    /// request's params.
    private func fake() throws -> (folder: URL, executable: URL, log: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("codex-untrusted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let log = folder.appendingPathComponent("threads.jsonl")
        let executable = folder.appendingPathComponent("fake-cli")
        let script = """
            #!/usr/bin/python3
            import json, sys
            log = open(\(String(reflecting: log.path)), "a")
            def say(message): print(json.dumps(message), flush=True)
            for line in sys.stdin:
                message = json.loads(line)
                if "id" not in message: continue
                method, params = message["method"], message.get("params", {})
                if method in ("thread/start", "thread/resume", "thread/fork"):
                    log.write(json.dumps({"method": method, "params": params}) + "\\n"); log.flush()
                    say({"id": message["id"], "result": {"thread": {"id": "t1"}, "model": "gpt-6-luna"}})
                elif method == "turn/start":
                    say({"id": message["id"], "result": {"turn": {"id": "u1", "status": "inProgress"}}})
                    say({"method": "item/completed", "params": {"threadId": "t1", "turnId": "u1", "item": {"type": "agentMessage", "id": "a1", "text": "A title"}}})
                else:
                    say({"id": message["id"], "result": {}})
            """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return (folder, executable, log)
    }

    private func logged(_ log: URL) throws -> [(method: String, params: JSONValue)] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
            let line = try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
            return (line["method"]?.string ?? "", line["params"] ?? .null)
        }
    }

    @Test func everyThreadKoreOpensThereKeepsTheFoldersConfigOff() async throws {
        let (folder, executable, log) = try fake()
        defer { try? FileManager.default.removeItem(at: folder) }
        var options = CodexSession.Options(cwd: folder, model: "gpt-6-luna", executable: executable)
        options.untrusted = true
        // A new chat, and its title from a thread of its own.
        let session = try await CodexSession.start(options)
        #expect(await session.generateTitle(from: "hello", model: "gpt-6-luna") == "A title")
        await session.close()
        // A chat reopened, and one forked.
        options.resume = "t1"
        try await CodexSession.start(options).close()
        options.forkAt = "u1"
        try await CodexSession.start(options).close()
        let threads = try logged(log)
        #expect(threads.map(\.method) == ["thread/start", "thread/start", "thread/resume", "thread/fork"])
        for thread in threads {
            #expect(thread.params["config"]?["projects"]?[folder.path]?["trust_level"]?.string == "untrusted", "\(thread.method)")
            #expect(thread.params["config"]?["projects"]?["/"]?["trust_level"]?.string == "untrusted", "\(thread.method)")
        }
        // The model switch's reopen.
        options.resume = nil
        options.forkAt = nil
        let reopen = CodexSession.reopenParams("t1", model: "gpt-6-luna", options, .askForApproval)
        #expect(reopen["config"]?["projects"]?[folder.path]?["trust_level"]?.string == "untrusted")
        // A trusted folder's threads carry only Kore's compaction pin (`CompactionPin`), no projects.
        options.untrusted = false
        let trusted = CodexSession.reopenParams("t1", model: "gpt-6-luna", options, .askForApproval)["config"]
        #expect(trusted?["projects"] == nil && trusted?["model_post_turn_compact_threshold_percent"]?.int == 100)
    }

    /// Any thread request Kore makes, now or later, gets its params from `Options.thread` (or the
    /// reopen's, made by it): a new one that builds its own fails here.
    @Test func noThreadRequestBuildsItsOwnParams() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        let request = try Regex(#""thread/(start|resume|fork)"\s*,\s*([^\n]{0,40})"#)
        var found = 0
        var strays: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in text.matches(of: request) {
                found += 1
                let params = String(match.output[2].substring ?? "")
                if !params.hasPrefix("options.thread(") && !params.hasPrefix("Self.reopenParams(") {
                    strays.append("\(file.lastPathComponent): \(match.output[0].substring ?? "")")
                }
            }
        }
        #expect(found >= 8)
        #expect(strays.isEmpty, "\(strays)")
    }
}
