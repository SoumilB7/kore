import Foundation
import Testing

@testable import KoreCore

/// A compacted chat's earlier prompts, read for its message rail each time it shows: read from
/// the file once while nothing is written to it.
@Suite("Earlier prompts")
struct EarlierPromptsTests {
    private func line(_ entry: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: entry), as: UTF8.self) + "\n"
    }

    private func user(_ id: String, _ parent: String?, _ text: String) -> [String: Any] {
        ["type": "user", "uuid": id, "parentUuid": parent.map { $0 as Any } ?? NSNull(), "message": ["role": "user", "content": text]]
    }

    private func answer(_ id: String, _ parent: String) -> [String: Any] {
        ["type": "assistant", "uuid": id, "parentUuid": parent, "message": ["id": "m-" + id, "role": "assistant", "content": [["type": "text", "text": "ok"]]]]
    }

    @Test func shownAgainWithNothingWrittenTheyAreNotReadAgain() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kore-prompts-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let entries = [user("u1", nil, "alpha"), answer("a1", "u1"), user("u2", "a1", "bravo"), answer("a2", "u2"), user("u3", "a2", "carry")]
        try entries.map { try line($0) }.joined().write(to: url, atomically: true, encoding: .utf8)
        let reader = ClaudeTranscript(file: url)
        let first = reader.prompts(before: "u3").map(\.text)
        #expect(first.contains("alpha") && first.contains("bravo"))
        // The same bytes' length, other words: what was read stands, nothing was read again.
        let changed = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "alpha", with: "ALPHA")
        try Data(changed.utf8).write(to: url)
        #expect(reader.prompts(before: "u3").map(\.text) == first)
        // Written to since: read again.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(try line(answer("a3", "u3")).utf8))
        try handle.close()
        #expect(reader.prompts(before: "u3").map(\.text).contains("ALPHA"))
    }
}
