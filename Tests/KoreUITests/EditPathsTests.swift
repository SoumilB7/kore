import Foundation
import Testing

@testable import KoreCore
@testable import KoreUI
@testable import src

@Suite("last work: what counts")
struct EditPathsTests {
    static func started(_ id: String, _ name: String, _ path: String?) -> ChatEvent {
        .toolStarted(ToolCall(id: id, name: name, detail: path ?? "", path: path))
    }
    static func finished(_ id: String, error: Bool = false) -> ChatEvent { .toolFinished(id: id, output: nil, isError: error) }
    static func changed(_ id: String, _ changes: [FileChange]) -> ChatEvent { .fileChanged(toolId: id, changes) }
    static func file(_ path: String, _ kind: FileChange.Kind = .update) -> FileChange { FileChange(path: path, kind: kind, hunks: []) }

    static func run(_ events: [ChatEvent]) -> [String] {
        var watch = EditPaths()
        return events.flatMap { watch.edited($0) }
    }

    @Test(arguments: ["Edit", "Write", "MultiEdit", "NotebookEdit"])
    func claudesEditToolsCountOnceTheyEndWell(_ tool: String) {
        #expect(Self.run([Self.started("t1", tool, "/w/a.swift"), Self.finished("t1")]) == ["/w/a.swift"])
        #expect(Self.run([Self.started("t1", tool, "/w/a.swift"), Self.finished("t1", error: true)]).isEmpty, "failed or denied")
        #expect(Self.run([Self.started("t1", tool, "/w/a.swift"), .toolStopped(id: "t1"), Self.finished("t1")]).isEmpty, "stopped")
    }

    @Test func commandsReadsAndRelativePathsDont() {
        #expect(Self.run([Self.started("b", "Bash", nil), Self.finished("b")]).isEmpty)
        #expect(Self.run([Self.started("r", "Read", "/w/a.swift"), Self.finished("r")]).isEmpty)
        #expect(Self.run([Self.started("e", "Edit", "a.swift"), Self.finished("e")]).isEmpty)
        #expect(!EditPaths.matters(.notice("hi", isError: false)) && EditPaths.matters(Self.finished("b")))
    }

    @Test func codexsFileChangesCountUnlessDeclined() {
        let patch = [Self.file("/w/new.swift", .add), Self.file("/w/b/moved.swift", .move(from: "/w/a/old.swift"))]
        #expect(Self.run([Self.changed("c1", patch), Self.finished("c1")]) == ["/w/a/old.swift", "/w/b/moved.swift", "/w/new.swift"])
        #expect(Self.run([Self.changed("c1", patch), Self.finished("c1", error: true)]).isEmpty, "declined or failed")
    }

    @Test func claudesChangeAfterItsEndStillNamesTheFile() {
        let events = [Self.started("t", "Write", "/w/a.md"), Self.finished("t"), Self.changed("t", [Self.file("/w/a.md", .add)])]
        #expect(Self.run(events) == ["/w/a.md", "/w/a.md"])
    }

    @Test func aReplayIsNeverLookedAt() {
        let replay = ChatEvent.replayed([Self.started("t", "Edit", "/w/a.swift"), Self.finished("t")])
        #expect(!EditPaths.matters(replay) && Self.run([replay]).isEmpty)
    }

    @Test func callsThatNeverEndDontPileUp() {
        var watch = EditPaths()
        for index in 0..<(EditPaths.most + 10) { _ = watch.edited(Self.started("t\(index)", "Edit", "/w/\(index)")) }
        let last = EditPaths.most + 9
        #expect(watch.edited(Self.finished("t\(last)")) == ["/w/\(last)"] && watch.edited(Self.finished("t0")).isEmpty)
    }

    @Test func theRowInAFewWords() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(LastWork.line("Fix the login", at: 1_000_000 - 7300, now: now) == "Last work — Fix the login · 2h ago")
        #expect(LastWork.line(nil, at: 1_000_000, now: now) == "Last work · just now")
    }
}
