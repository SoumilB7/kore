import Foundation
import Testing

@testable import KoreCore
@testable import KoreUI

/// A folder's Info popup (the owner, 2026-12-04): a line per fact, "Counting…" until done,
/// "at least" past the limit, the three biggest with their kind, a refusal as one line.
@Suite("folder info lines") @MainActor
struct FolderInfoTests {
    static func said(_ lines: [OptionItem]) -> [String] {
        lines.map { $0.separator ? "—" : [$0.glyph.map { "[\($0)]" }, $0.title, $0.key].compactMap { $0 }.joined(separator: " ") }
    }

    @Test func countingThenDone() {
        let running = FolderUsage(bytes: 1_500_000, files: 1204, folders: 88,
                                  biggest: [.init(name: "node_modules", bytes: 1_200_000, folder: true), .init(name: "clip.mov", bytes: 200_000, folder: false)])
        let lines = FolderInfo.lines(running, failure: nil)
        #expect(Self.said(lines) == ["Size 1.5 MB", "Holds 1,204 files · 88 folders", "—", "[folder] node_modules 1.2 MB", "[doc] clip.mov 200 KB", "—", "Counting…"])
        #expect(lines.allSatisfy { $0.separator || ($0.fact && $0.action == nil) }, "nothing to choose")
        var done = running
        done.done = true
        done.modified = 1_700_000_000_000
        let finished = Self.said(FolderInfo.lines(done, failure: nil))
        #expect(!finished.contains("Counting…") && finished.last?.hasPrefix("Modified ") == true)
    }

    @Test func atTheLimitItSaysAtLeast() {
        let usage = FolderUsage(bytes: 9_000_000_000, files: 1, folders: 0, done: true, limited: true)
        #expect(Self.said(FolderInfo.lines(usage, failure: nil)).prefix(2) == ["Size at least 9 GB", "Holds at least 1 file · 0 folders"])
    }

    @Test func emptyAndRefused() {
        #expect(Self.said(FolderInfo.lines(FolderUsage(done: true), failure: nil)) == ["Size Zero KB", "Holds Nothing"])
        #expect(Self.said(FolderInfo.lines(FolderUsage(), failure: "mybox needs an update to count folders")) == ["mybox needs an update to count folders"])
    }
}
