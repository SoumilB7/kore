import Foundation
import KoreCore
import Testing

@testable import KoreUI
@testable import src

/// Folder trust (the owner, 2026-12-03, from the file audit's M3 and M4): Kore's own record (0600)
/// of which folders are trusted; every folder Kore had before is; a restricted folder's Claude
/// launches load the user's settings only, and its own Pythons aren't run to look for kernels.
/// Temp folders only: nothing in the owner's homes.
@Suite("Folder trust", .serialized) @MainActor
struct FolderTrustTests {
    static func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.resolvingSymlinksInPath()
    }

    @Test func undecidedIsRestrictedOnTheMacAndKeptOnceDecided() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("support/folder-trust.json")
        let (repo, mine) = (root.appendingPathComponent("repo"), root.appendingPathComponent("mine"))
        let trust = FolderTrust(file: file)
        #expect(trust.state(repo) == nil && trust.isRestricted(repo))
        trust.set(repo, .restricted)
        trust.set(mine, .trusted)
        // Kept in Kore's own file, the owner's to read only.
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let again = FolderTrust(file: file)
        #expect(again.state(repo) == .restricted && again.state(mine) == .trusted)
        #expect(again.isRestricted(repo) && !again.isRestricted(mine))
        // The same folder however it's written.
        #expect(again.state(URL(fileURLWithPath: mine.path + "/")) == .trusted)
        #expect(again.state(URL(fileURLWithPath: root.path + "/x/../mine")) == .trusted)
    }

    @Test func anotherNameForAFolderIsTheSameFolder() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let trust = FolderTrust(file: root.appendingPathComponent("t.json"))
        trust.set(real, .restricted)
        #expect(trust.state(link) == .restricted)
    }

    @Test func aFileTakesItsNearestDecidedFolder() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let trust = FolderTrust(file: root.appendingPathComponent("t.json"))
        let repo = root.appendingPathComponent("repo")
        trust.set(repo, .trusted)
        trust.set(repo.appendingPathComponent("vendor/clone"), .restricted)
        #expect(!trust.isRestricted(containing: repo.appendingPathComponent("notes/a.ipynb")))
        #expect(trust.isRestricted(containing: repo.appendingPathComponent("vendor/clone/x/b.ipynb")))
        // Under no decided folder: as undecided counts.
        #expect(trust.isRestricted(containing: root.appendingPathComponent("loose/c.ipynb")))
        #expect(!FolderTrust(file: root.appendingPathComponent("h.json"), undecided: .trusted).isRestricted(containing: root.appendingPathComponent("loose")))
    }

    @Test func theFoldersKoreHadBeforeAreTrustedOnceAndOnlyThen() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("t.json")
        let (old, new) = (root.appendingPathComponent("old"), root.appendingPathComponent("new"))
        let first = FolderTrust(file: file)
        #expect(first.isNew)
        first.seed([old])
        #expect(first.state(old) == .trusted && first.state(new) == nil)
        // A record there: never again, a later folder is asked about.
        let later = FolderTrust(file: file)
        #expect(!later.isNew)
        later.seed([new])
        #expect(later.state(new) == nil)
        // A box's folders the same, once per box; a box's are its own.
        later.seed(box: "mybox", folders: ["/home/u/app"])
        later.seed(box: "mybox", folders: ["/home/u/later"])
        #expect(later.state(box: "mybox", folder: "/home/u/app/") == .trusted)
        #expect(later.state(box: "mybox", folder: "/home/u/later") == nil && later.isRestricted(box: "mybox", folder: "/home/u/later"))
        later.set(box: "mybox", folder: "/home/u/later", .trusted)
        #expect(!FolderTrust(file: file).isRestricted(box: "mybox", folder: "/home/u/later"))
        #expect(FolderTrust(file: file).state(URL(fileURLWithPath: "/home/u/later")) == nil)
    }

    @Test func aRestrictedClaudeLaunchLoadsTheUsersSettingsOnly() {
        // Seen on claude 2.1.318 in a temp home: a project SessionStart hook and a `.mcp.json`
        // server ran without it, neither with it, and `--settings` hooks (Kore's) still ran.
        #expect(ClaudeBackend.trustArguments(restricted: true) == ["--setting-sources", "user"])
        #expect(ClaudeBackend.trustArguments(restricted: false).isEmpty)
    }

    @Test func aRestrictedCodexThreadTrustsNoProjectAboveIt() {
        // Seen on codex-cli 0.170.0 in a temp CODEX_HOME: the folder's `.codex` layer used
        // without it, not with it, also under a trusted repo root.
        let config = CodexSession.untrustedProjects(URL(fileURLWithPath: "/u/repo/sub/"))
        let projects = config["projects"]?.object ?? [:]
        #expect(Set(projects.keys) == ["/u/repo/sub", "/u/repo", "/u", "/"])
        #expect(projects.values.allSatisfy { $0["trust_level"]?.string == "untrusted" })
    }

    @Test func aRestrictedFoldersOwnPythonIsntRunToLookForAKernel() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo")
        let python = repo.appendingPathComponent(".venv/bin/python")
        try FileManager.default.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        let marker = root.appendingPathComponent("ran")
        try "#!/bin/sh\necho ran >> '\(marker.path)'\nexit 1\n".write(to: python, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let engine = JupyterEngine(home: root.appendingPathComponent("jupyter"))
        _ = await engine.otherKernels(near: repo, trusted: false)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        _ = await engine.otherKernels(near: repo, trusted: true)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func testsAndStorylinesNeverAskUnlessOneSays() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(!Workspace.asksTrust(root))
        StorylineSeams.asksFolderTrust = true
        defer { StorylineSeams.asksFolderTrust = nil }
        #expect(Workspace.asksTrust(root))
    }
}
