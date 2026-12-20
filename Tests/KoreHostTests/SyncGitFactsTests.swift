import Foundation
import Testing

@testable import KoreCore
@testable import KoreHost

@Suite("the box reads git's ignores for sync")
struct SyncGitFactsTests {
    final class Repos {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kore-gitfacts-\(UUID().uuidString)", isDirectory: true)
        var home: URL { root.appendingPathComponent("home", isDirectory: true) }
        var env: [String: String] {
            ["HOME": home.path, "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path, "GIT_CONFIG_NOSYSTEM": "1"]
        }

        init() throws {
            try write("home/.config/git/ignore", "*.globalignored\n")
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func write(_ path: String, _ text: String = "x\n") throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func git(_ folder: String, _ args: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git", "-C", root.appendingPathComponent(folder).path] + args
            process.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "git \(args)")
        }
    }

    @Test func eachWorktreeBringsItsExcludesAndItsTrackedHeavyFiles() async throws {
        let repos = try Repos()
        for file in ["sync/wt-a/src/a.swift", "sync/wt-a/node_modules/keep/index.js", "sync/wt-a/node_modules/keep/junk.js", "sync/wt-a/build/real.c",
            "sync/wt-a/build/out.o", "sync/wt-a/a.secret", "sync/wt-a/src/t.secret", "sync/wt-a/x.globalignored", "sync/wt-b/b.secret", "sync/notes.md"]
        {
            try repos.write(file)
        }
        try repos.git("sync/wt-a", "init", "-q")
        try repos.write("sync/wt-a/.git/info/exclude", "*.secret\n")
        try repos.git("sync/wt-a", "add", "-f", "node_modules/keep/index.js", "src/t.secret", "build/real.c")
        let tree = SyncTree(root: repos.root.appendingPathComponent("sync"))
        let facts = await SyncGitFacts.read(tree, env: repos.env)
        #expect(facts.rules["wt-a"]?.contains("*.secret") == true && facts.rules["wt-a"]?.contains("*.globalignored") == true, "\(facts.rules)")
        #expect(facts.rules["wt-b"] == nil, "not a repo: nothing of wt-a's applies there")
        #expect(facts.tracked == ["wt-a/build/real.c", "wt-a/node_modules/keep/index.js", "wt-a/src/t.secret"])
        tree.use(facts)
        #expect(Set(tree.list().keys) == [
            "notes.md", "wt-a/src/a.swift", "wt-a/src/t.secret", "wt-a/node_modules/keep/index.js", "wt-a/build/real.c", "wt-b/b.secret",
        ])
    }

    @Test func aFolderInsideARepoTakesTheIgnoresAboveIt() async throws {
        let repos = try Repos()
        for file in ["repo/sub/a.swift", "repo/sub/x.log", "repo/sub/gen/g.c", "repo/sub/keep/gen/k.c", "repo/other/o.c"] { try repos.write(file) }
        try repos.write("repo/.gitignore", "*.log\n/sub/gen/\n/other/\n")
        try repos.git("repo", "init", "-q")
        let tree = SyncTree(root: repos.root.appendingPathComponent("repo/sub"))
        let facts = await SyncGitFacts.read(tree, env: repos.env)
        tree.use(facts)
        #expect(Set(tree.list().keys) == ["a.swift", "keep/gen/k.c"], "\(facts.rules)")
    }

    @Test func noRepoNoFacts() async throws {
        let repos = try Repos()
        try repos.write("plain/a.txt")
        #expect(await SyncGitFacts.read(SyncTree(root: repos.root.appendingPathComponent("plain")), env: repos.env) == SyncGitFacts())
    }

    @MainActor @Test func theListCarriesTheFactsOnceAndACappedOneNamesTheBulk() throws {
        let facts = SyncGitFacts(rules: ["": "*.secret"], tracked: ["node_modules/k.js"])
        let files = Dictionary(uniqueKeysWithValues: (0..<(SyncWatch.piece + 1)).map { ("f\($0)", SyncStat(size: 1, mtime: 1)) })
        let pieces = SyncWatch.all(files, folder: "/w", watching: (true, nil, nil), id: "w1", git: facts).map {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
        #expect(pieces.count == 2 && pieces[0]?["git"] != nil && pieces[1]?["git"] == nil)
        let sent = try JSONDecoder().decode(SyncGitFacts.self, from: JSONSerialization.data(withJSONObject: pieces[0]?["git"] ?? [:]))
        #expect(sent == facts)
        let capped = try #require(SyncWatch.all(nil, folder: "/w", watching: (true, nil, nil), biggest: "wt-a/apps/web").first)
        let said = try #require(JSONSerialization.jsonObject(with: capped) as? [String: Any])
        #expect(said["capped"] as? Int == SyncWatch.fileCap && said["biggest"] as? String == "wt-a/apps/web")
    }
}
