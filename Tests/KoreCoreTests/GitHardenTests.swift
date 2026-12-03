import Foundation
import Testing

@testable import KoreCore

/// A folder's own git config runs nothing Kore's git reads start (the file audit's X1,
/// 2026-12-03). The fixture is the audit's PoC repo made fresh (`Tests/Fixtures/hostile-git`):
/// under Kore's old environment each way in touches its marker; under `Git`'s, none does, and
/// each reader still answers. An honest repo reads exactly as git itself reads it.
@Suite("git hardened")
struct GitHardenTests {
    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/hostile-git")

    /// The PoC repo and its markers' folder, in a temp folder of its own.
    struct Hostile {
        let top: URL
        var repo: URL { top.appendingPathComponent("repo") }
        var marks: URL { top.appendingPathComponent("marks") }

        init() throws {
            top = FileManager.default.temporaryDirectory.appendingPathComponent("hostile-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: top, withIntermediateDirectories: true)
            let made = GitHardenTests.shell(["/bin/sh", GitHardenTests.fixture.appendingPathComponent("make.sh").path, repo.path, marks.path], in: top)
            #expect(made == 0, "make.sh")
        }

        /// The markers left since the last look, and cleared.
        func left() -> Set<String> {
            let names = Set((try? FileManager.default.contentsOfDirectory(atPath: marks.path)) ?? [])
            for name in names { try? FileManager.default.removeItem(at: marks.appendingPathComponent(name)) }
            return names
        }

        func finish() { try? FileManager.default.removeItem(at: top) }
    }

    @discardableResult
    static func shell(_ argv: [String], in folder: URL, env: [String: String] = [:]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        process.currentDirectoryURL = folder
        process.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Kore's git environment before the fix: quotepath, no prompt, no optional locks.
    static let oldEnvironment = [
        "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.quotepath", "GIT_CONFIG_VALUE_0": "false", "GIT_TERMINAL_PROMPT": "0",
        "GIT_OPTIONAL_LOCKS": "0",
    ]

    /// The PoC, reproduced: Kore's own git calls, with its old environment, run the folder's
    /// commands (each limited to the file that shows its way in).
    @Test(arguments: [
        (["status", "--porcelain=v1", "-z", "--ignored", "--untracked-files=normal", "--", "."], ["fsmonitor", "sub-clean", "sub-fsmonitor"]),
        (["ls-files", "-co", "--exclude-standard", "-z"], ["fsmonitor"]),
        (["--no-optional-locks", "diff", "--relative", "-M", "--no-color", "--no-ext-diff", "--", "a.txt"], ["fsmonitor", "clean", "smudge", "textconv"]),
        (["--no-optional-locks", "diff", "--relative", "-M", "--no-color", "--no-ext-diff", "--", "c.txt"], ["fsmonitor", "included"]),
        (["--no-optional-locks", "diff", "--relative", "-M", "--no-color", "--no-ext-diff", "--", "z.txt"], ["fsmonitor", "process"]),
        (["add", "-A", "--", "a.txt"], ["fsmonitor", "clean", "hook"]),
    ])
    func theOldEnvironmentRanTheFoldersCommands(args: [String], marks: [String]) throws {
        let hostile = try Hostile()
        defer { hostile.finish() }
        let index = hostile.top.appendingPathComponent("index")
        try FileManager.default.copyItem(at: hostile.repo.appendingPathComponent(".git/index"), to: index)
        Self.shell(["/usr/bin/git"] + args, in: hostile.repo, env: Self.oldEnvironment.merging(["GIT_INDEX_FILE": index.path]) { $1 })
        #expect(hostile.left() == Set(marks))
    }

    /// Every reader Kore has, on the Mac and through kore-host: none of the folder's commands
    /// runs, and each still answers.
    @Test func noReaderRunsTheFoldersCommands() async throws {
        let hostile = try Hostile()
        defer { hostile.finish() }
        let repo = hostile.repo
        _ = hostile.left()

        let status = try #require(await GitStatus.read(repo))
        let top = try #require(await Git.run(["rev-parse", "--show-toplevel"], in: repo)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(status.state(of: top + "/a.txt") == .modified)
        #expect(hostile.left() == [], "status")

        let states = try #require(await GitStatus.states(in: repo, prefix: ""))
        #expect(states["a.txt"] == .modified && states["z.txt"] == .modified && states["sub"] == nil)
        #expect(hostile.left() == [], "status v2")

        #expect(await FileIndex.files(in: repo).contains("a.txt"))
        #expect(hostile.left() == [], "quick open")

        let diff = try #require(await GitDiff.text(in: repo, path: nil, staged: false))
        #expect(diff.contains("+change") && diff.contains("a.txt") && diff.contains("z.txt"))
        #expect(hostile.left() == [], "diff")

        #expect(await GitBaseline.head(of: repo.appendingPathComponent("a.txt")) == "hello\n")
        #expect(hostile.left() == [], "baseline")

        let before = try #require(await GitSnapshot.take(repo))
        try Data("hello\nchange\nmore\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
        let after = try #require(await GitSnapshot.take(repo, after: before))
        #expect(await before.changes(to: after).map { URL(fileURLWithPath: $0.path).lastPathComponent } == ["a.txt"])
        #expect(hostile.left() == [], "snapshot")
        // The submodule keeps the commit the index records.
        let recorded = try #require(await Git.run(["ls-files", "-s", "--", "sub"], in: repo)).output.split(separator: " ").dropFirst().first
        let kept = try #require(await Git.run(["ls-tree", after.treeId, "--", "sub"], in: repo)).output.split(separator: " ").dropFirst(2).first
        #expect(recorded.map(String.init) == kept?.split(separator: "\t").first.map(String.init))
    }

    /// The drivers the folder's config names, its include's too, are the ones emptied; the
    /// owner's own (global: `git lfs install`'s) aren't.
    @Test func theFoldersDriversAreFoundTheOwnersKept() async throws {
        let hostile = try Hostile()
        defer { hostile.finish() }
        let git = try await CLIExecutable.resolve("git")
        #expect(await Git.repoFilters(git, in: hostile.repo) == ["evil", "evilproc", "inc"])
        #expect(hostile.left() == [])
        let listed = [
            "global", "filter.lfs.clean\ngit-lfs clean -- %f", "global", "filter.lfs.process\ngit-lfs filter-process",
            "local", "filter.evil.clean\ntouch x", "global", "filter.mixed.clean\na", "local", "filter.mixed.smudge\nb",
            "local", "filter.Some.Name.process\nx", "local", "user.name\nx", "worktree", "filter.wt.required", "global", "filter.over.clean\na",
            "local", "filter.over.clean\nb", "local", "filter.back.clean\nb", "global", "filter.back.clean\na", "unknown", "filter.odd.clean\nx",
        ].joined(separator: "\0") + "\0"
        #expect(Git.filters(scoped: listed) == ["Some.Name", "evil", "mixed", "odd", "over", "wt"])
        #expect(Git.filterName("filter.a.b.c.clean") == "a.b.c" && Git.filterName("filter..clean") == nil && Git.filterName("diff.x.textconv") == nil)
        #expect(Git.scrub(["x"]).map(\.key) == ["filter.x.clean", "filter.x.smudge", "filter.x.process", "filter.x.required"])
    }

    /// The owner's environment that names programs, or config or a repo of its own, is dropped;
    /// the rest is kept, and the forced config and no-fetch come last.
    @Test func theEnvironmentNamesNoProgramGitWouldStart() {
        let base = [
            "PATH": "/usr/bin", "HOME": "/h", "GIT_CONFIG_GLOBAL": "/h/g", "GIT_PAGER": "evil", "GIT_SSH_COMMAND": "evil", "GIT_ASKPASS": "evil",
            "GIT_EXTERNAL_DIFF": "evil", "GIT_CONFIG_PARAMETERS": "'core.fsmonitor'='evil'", "GIT_CONFIG_COUNT": "99", "GIT_CONFIG_KEY_98": "x",
            "GIT_CONFIG_VALUE_98": "y", "GIT_DIR": "/elsewhere", "EDITOR": "evil",
        ]
        let env = Git.environment(base, ["GIT_INDEX_FILE": "/tmp/i"], Git.forced)
        for key in ["GIT_SSH_COMMAND", "GIT_ASKPASS", "GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_KEY_98", "GIT_CONFIG_VALUE_98", "GIT_DIR", "EDITOR"] {
            #expect(env[key] == nil, "\(key)")
        }
        #expect(env["PATH"] == "/usr/bin" && env["HOME"] == "/h" && env["GIT_CONFIG_GLOBAL"] == "/h/g" && env["GIT_INDEX_FILE"] == "/tmp/i")
        #expect(env["GIT_PAGER"] == "cat" && env["GIT_ALLOW_PROTOCOL"] == "none" && env["GIT_NO_LAZY_FETCH"] == "1")
        #expect(env["GIT_CONFIG_COUNT"] == String(Git.forced.count))
        let forced = (0..<Git.forced.count).map { (env["GIT_CONFIG_KEY_\($0)"] ?? "", env["GIT_CONFIG_VALUE_\($0)"] ?? "") }
        #expect(forced.map(\.0) == Git.forced.map(\.key) && forced.map(\.1) == Git.forced.map(\.value))
        for key in ["core.fsmonitor", "core.hooksPath", "credential.helper", "core.askPass", "core.sshCommand", "protocol.allow", "diff.external"] {
            #expect(Git.forced.contains { $0.key == key }, "\(key)")
        }
    }

    /// An honest repo: status, diff and a snapshot's tree are exactly git's own.
    @Test func anHonestRepoReadsAsGitReadsIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("honest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func write(_ name: String, _ text: String) throws {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        func plain(_ args: [String], env: [String: String] = [:]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = args
            process.currentDirectoryURL = dir
            process.environment = ProcessInfo.processInfo.environment.merging(Self.oldEnvironment.merging(env) { $1 }) { $1 }
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        _ = try plain(["init", "-q"])
        try write(".gitignore", "build/\n")
        try write("a.txt", "one\ntwo\n")
        try write("gone.txt", "g\n")
        try write("moved.txt", "a long enough line to be seen as moved\n")
        try write("dir/b.txt", "bee\n")
        _ = try plain(["add", "-A"])
        _ = try plain(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "one"])
        try write("a.txt", "one\nTWO\n")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("gone.txt"))
        _ = try plain(["mv", "moved.txt", "renamed.txt"])
        try write("new.txt", "n\n")
        try write("build/out.o", "o")
        try write("dir/b.txt", "bee\nsee\n")

        let v1 = ["status", "--porcelain=v1", "-z", "--ignored", "--untracked-files=normal", "--", "."]
        let top = try plain(["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(await GitStatus.read(dir) == GitStatus.parse(try plain(v1), root: top))
        let v2 = ["--no-optional-locks", "status", "--porcelain=v2", "-z", "--ignored", "--untracked-files=normal", "--", "."]
        #expect(await GitStatus.states(in: dir, prefix: "") == GitStatus.parseV2(try plain(v2), prefix: ""))
        let diff = try plain(["--no-optional-locks", "diff", "--relative", "-M", "--no-color", "--no-ext-diff", "--", "."])
        #expect(await GitDiff.text(in: dir, path: nil, staged: false) == diff && diff.contains("+TWO"))
        let staged = try plain(["--no-optional-locks", "diff", "--relative", "-M", "--no-color", "--no-ext-diff", "--cached", "--", "."])
        #expect(await GitDiff.text(in: dir, path: nil, staged: true) == staged)

        let index = dir.appendingPathComponent(".git/plain-index")
        try FileManager.default.copyItem(at: dir.appendingPathComponent(".git/index"), to: index)
        _ = try plain(["add", "-A", "--", "."], env: ["GIT_INDEX_FILE": index.path])
        let tree = try plain(["write-tree"], env: ["GIT_INDEX_FILE": index.path]).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(await GitSnapshot.take(dir)?.treeId == tree)
    }
}
