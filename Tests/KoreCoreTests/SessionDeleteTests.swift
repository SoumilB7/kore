import Foundation
import Testing

@testable import KoreCore

/// Deleting an archived chat for good (the owner via Kore-main, 2026-12-03): exactly that
/// session's files, in a temp home only (never the real ~/.claude or ~/.codex), and Codex's own
/// `thread/delete`.
@Suite("deleting an archived chat for good")
struct SessionDeleteTests {
    let id = "5e55d0a1-0000-4000-8000-000000000001"

    /// A temp `projects` with one folder's transcripts: the session's, its folder, and neighbours
    /// that only look like it.
    func home() throws -> (root: URL, projects: URL, transcript: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("session-delete-\(UUID())", isDirectory: true)
        let project = root.appendingPathComponent("projects/-tmp-app", isDirectory: true)
        try FileManager.default.createDirectory(at: project.appendingPathComponent("\(id)/subagents"), withIntermediateDirectories: true)
        let transcript = project.appendingPathComponent("\(id).jsonl")
        try Data(repeating: 0x61, count: 120_000).write(to: transcript)
        try Data(repeating: 0x62, count: 40_000).write(to: project.appendingPathComponent("\(id)/subagents/agent-1.jsonl"))
        for neighbour in ["\(id)-other.jsonl", "\(id).jsonl.bak", "5e55d0a1-0000-4000-8000-000000000002.jsonl"] {
            try Data("keep".utf8).write(to: project.appendingPathComponent(neighbour))
        }
        return (root, root.appendingPathComponent("projects"), transcript)
    }

    @Test func claudesAreItsTranscriptAndItsFolderAndNothingElse() throws {
        let (root, projects, transcript) = try home()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = SessionDelete.claudeFiles(id, transcript: transcript, projects: projects)
        let folder = transcript.deletingLastPathComponent().appendingPathComponent(id, isDirectory: true)
        #expect(files.map(\.lastPathComponent) == ["\(id).jsonl", id])
        #expect(SessionDelete.bytes(files) >= 160_000, "\(SessionDelete.bytes(files))")
        #expect(SessionDelete.remove(files))
        #expect(!FileManager.default.fileExists(atPath: transcript.path) && !FileManager.default.fileExists(atPath: folder.path))
        let left = try FileManager.default.contentsOfDirectory(atPath: transcript.deletingLastPathComponent().path).sorted()
        #expect(left == ["\(id)-other.jsonl", "\(id).jsonl.bak", "5e55d0a1-0000-4000-8000-000000000002.jsonl"].sorted(), "\(left)")
    }

    @Test func anythingButThatSessionsOwnNameIsNone() throws {
        let (root, projects, transcript) = try home()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = transcript.deletingLastPathComponent()
        // Not that session's name, not a plain id, or not one folder down in projects.
        #expect(SessionDelete.claudeFiles("5e55d0a1-0000-4000-8000-000000000002", transcript: transcript, projects: projects).isEmpty)
        for bad in ["../\(id)", "\(id)/x", "", "-", "a b", "*"] {
            #expect(SessionDelete.claudeFiles(bad, transcript: project.appendingPathComponent("\(bad).jsonl"), projects: projects).isEmpty, "\(bad)")
        }
        #expect(SessionDelete.claudeFiles(id, transcript: transcript, projects: root).isEmpty)
        #expect(SessionDelete.claudeFiles(id, transcript: transcript, projects: project).isEmpty)
        #expect(FileManager.default.fileExists(atPath: transcript.path))
        #expect(SessionDelete.shown(3_100_000_000) == "3.1 GB")
    }

    /// Codex's own delete: `thread/delete` with the thread's id, on a stand-in app-server that
    /// only records what it's asked (no installed CLI, no CODEX_HOME read).
    @Test func codexDeletesItsThreadItself() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("codex-delete-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let asked = folder.appendingPathComponent("asked.jsonl")
        let fake = folder.appendingPathComponent("fake-codex")
        let script = """
            #!/usr/bin/python3
            import json, sys
            out = open("\(asked.path)", "a")
            for line in sys.stdin:
                message = json.loads(line)
                if "id" not in message: continue
                out.write(json.dumps({"method": message.get("method"), "params": message.get("params")}) + "\\n"); out.flush()
                print(json.dumps({"id": message["id"], "result": {}}), flush=True)
            """
        try script.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        try await CodexHistory.delete("019a2b3c-4d5e-7f00-8000-00000000d0a1", in: folder, executable: fake)
        let lines = try String(contentsOf: asked, encoding: .utf8).split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        let delete = try #require(lines.first { $0["method"] as? String == "thread/delete" })
        #expect((delete["params"] as? [String: Any])?["threadId"] as? String == "019a2b3c-4d5e-7f00-8000-00000000d0a1")
        #expect(!lines.contains { ($0["method"] as? String)?.contains("archive") == true })
    }
}
