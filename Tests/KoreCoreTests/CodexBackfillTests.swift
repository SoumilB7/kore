import Foundation
import Testing

@testable import KoreCore

@Suite("Codex resume while its state db backfills")
struct CodexBackfillTests {
    private func fake() throws -> (folder: URL, executable: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("codex-backfill-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let executable = folder.appendingPathComponent("fake-cli")
        let script = """
            #!/usr/bin/python3
            import json, sys
            def say(message): print(json.dumps(message), flush=True)
            resuming = None
            turn = {"id": "u1", "status": "completed", "items": [
                {"type": "userMessage", "id": "m1", "content": [{"type": "text", "text": "Draw it"}]},
                {"type": "agentMessage", "id": "a1", "text": "Drawn."}]}
            for line in sys.stdin:
                message = json.loads(line)
                if "id" not in message: continue
                method = message["method"]
                if method == "thread/resume":
                    resuming = message["id"]
                elif method == "thread/turns/list" and resuming is not None:
                    say({"id": message["id"], "result": {"data": [], "nextCursor": None}})
                    say({"id": resuming, "result": {"thread": {"id": "t1"}, "model": "gpt-6-luna"}})
                    resuming = None
                elif method == "thread/turns/list":
                    say({"id": message["id"], "result": {"data": [turn], "nextCursor": None}})
                else:
                    say({"id": message["id"], "result": {}})
            """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return (folder, executable)
    }

    @Test func aResumedThreadsNewestTurnsArriveThoughTheFirstPageCameBackEmpty() async throws {
        let (folder, executable) = try fake()
        defer { try? FileManager.default.removeItem(at: folder) }
        var options = CodexSession.Options(cwd: folder, model: "gpt-6-luna", executable: executable)
        options.resume = "t1"
        let session = try await CodexSession.launch(options)
        let page = try await session.open(page: 10)
        await session.close()
        #expect(page?.turns.count == 1)
        #expect(page?.turns.first?["items"]?.array?.last?["text"]?.string == "Drawn.")
    }
}
