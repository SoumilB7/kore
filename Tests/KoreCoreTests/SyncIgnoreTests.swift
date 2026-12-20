import Foundation
import Testing

@testable import KoreCore

@Suite("what sync skips: git's ignores and the heavy folders")
struct SyncIgnoreTests {
    final class Folder {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kore-ignore-\(UUID().uuidString)", isDirectory: true)
        let tree: SyncTree

        init(_ files: [String]) throws {
            for file in files {
                let url = root.appendingPathComponent(file)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("\(file)\n".utf8).write(to: url)
            }
            tree = SyncTree(root: root)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var synced: Set<String> { Set(tree.list().keys) }
    }

    static let heavy = ["node_modules", ".venv", "venv", "__pycache__", ".next", "dist", "build", "target"]

    @Test func theHeavyFoldersAndGitAreSkippedByDefault() throws {
        let folder = try Folder(["src/a.swift", ".git", "wt/.git"] + Self.heavy.flatMap { ["\($0)/x.js", "wt/\($0)/deep/y.js"] })
        #expect(folder.synced == ["src/a.swift"])
        for name in Self.heavy { #expect(folder.tree.ignored("wt/\(name)/deep/y.js"), "\(name)") }
        #expect(folder.tree.scan(fileCap: 10, folderCap: 10).files.map { Set($0.keys) } == ["src/a.swift"], "the cap counts only what syncs")
    }

    @Test func aTrackedFileInASkippedFolderSyncsAndNothingElseThere() throws {
        let folder = try Folder(["node_modules/keep/index.js", "node_modules/keep/junk.js", "node_modules/other/x.js", "build/gen.c", "build/out.o", "a.txt"])
        #expect(folder.tree.use(SyncGitFacts(tracked: ["node_modules/keep/index.js", "build/gen.c"])))
        #expect(!folder.tree.use(SyncGitFacts(tracked: ["node_modules/keep/index.js", "build/gen.c"])), "the same facts change nothing")
        #expect(folder.synced == ["a.txt", "node_modules/keep/index.js", "build/gen.c"])
        #expect(!folder.tree.ignored("node_modules") && !folder.tree.ignored("node_modules/keep"), "a folder holding tracked files is walked")
        #expect(folder.tree.ignored("node_modules/keep/junk.js") && folder.tree.ignored("node_modules/other"))
        #expect(folder.tree.listChecked(at: "node_modules").files.keys.sorted() == ["node_modules/keep/index.js"])
        #expect(folder.tree.scan(fileCap: 10, folderCap: 10).files.map { Set($0.keys) } == folder.synced)
    }

    @Test func theBoxsExcludesApplyPerRepoBelowItsOwnGitignore() throws {
        let folder = try Folder(["wt-a/x.secret", "wt-a/keep.secret", "wt-a/.gitignore", "wt-b/x.secret", "top.txt", "wt-a/top.txt"])
        try Data("!keep.secret\n".utf8).write(to: folder.root.appendingPathComponent("wt-a/.gitignore"))
        folder.tree.use(SyncGitFacts(rules: ["wt-a": "*.secret\n", "": "/top.txt\n"]))
        #expect(folder.synced == ["wt-a/keep.secret", "wt-a/.gitignore", "wt-a/top.txt", "wt-b/x.secret"])
        folder.tree.use(SyncGitFacts())
        #expect(folder.synced.count == 6, "facts taken back: the rules go with them")
    }

    @Test func thePausedLineNamesWhereMostFilesAre() throws {
        let bulk = (0..<30).map { "wt-a/apps/web/gen/f\($0).js" } + (0..<4).map { "wt-a/apps/web/src/s\($0).js" }
        let folder = try Folder(bulk + (0..<6).map { "wt-b/b\($0).txt" } + ["wt-a/node_modules/n.js"])
        #expect(folder.tree.heaviest(cap: 1000) == "wt-a/apps/web/gen")
        let even = try Folder((0..<5).flatMap { ["one/a\($0)", "two/b\($0)"] })
        #expect(even.tree.heaviest(cap: 1000).map { ["one", "two"].contains($0) } == true, "no folder holds most: the biggest at the top")
        #expect(try Folder(["a.txt"]).tree.heaviest(cap: 10) == nil)
    }

    @Test func anIgnoreFileAboveTheFolderIsReadAsIfFromIt() {
        let text = "#c\n*.log\nb/\n/sub/a.txt\n/other/x\n**/z\n!/sub/keep\nsub/*/gen/\n/sub\n"
        #expect(SyncGitFacts.rebase(text, under: "sub") == "*.log\nb/\n/a.txt\n**/z\n!/keep\n/*/gen/")
        #expect(SyncGitFacts.rebase("/s*/q/r\n", under: "sub/q") == "/r")
        #expect(SyncGitFacts.rebase(text, under: "") == text)
    }
}
