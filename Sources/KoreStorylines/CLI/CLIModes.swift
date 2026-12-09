import Foundation
import KoreCore
import KoreUI
import src

@MainActor
package final class CLIModes {
    package enum Mode: Sendable, Equatable {
        case scripted
        case process
        case live(model: String)
    }

    package let mode: Mode
    package let run: URL
    package let cassettes: URL
    let fakeCLI: URL?
    package let record: Bool

    package var codexHome: URL { run.appendingPathComponent("codex-home") }
    var claudeStore: URL { run.appendingPathComponent("claude-store") }

    private var current: (name: String, folder: URL)?

    package init(mode: Mode, run: URL, cassettes: URL, fakeCLI: URL? = nil, record: Bool = false) {
        self.mode = mode
        self.run = run
        self.cassettes = cassettes
        self.fakeCLI = fakeCLI
        self.record = record
    }

    func installRun() throws {
        let files = FileManager.default
        try files.createDirectory(at: codexHome, withIntermediateDirectories: true)
        try files.createDirectory(at: claudeStore, withIntermediateDirectories: true)
        TurnChangeLog.root.value = run.appendingPathComponent("turn-changes")
        FileRestore.root.value = run.appendingPathComponent("file-history")
        let trash = run.appendingPathComponent("trash", isDirectory: true)
        FileRestore.trasher.value = { url in
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
        }
        UsagePaths.host.value = UsagePaths(
            support: run.appendingPathComponent("usage"), caches: run.appendingPathComponent("usage-index"),
            claudeProjects: claudeStore.appendingPathComponent("projects"), codexSessions: codexHome.appendingPathComponent("sessions"))
        HandoffRecords.root.value = run.appendingPathComponent("handoffs")
        ArsenalRecords.root.value = run.appendingPathComponent("arsenal-messages")
        switch mode {
        case .scripted:
            ScriptedWorld.shared.install()
            ScriptedAccounts.shared.install()
        case .process:
            guard fakeCLI != nil else { throw CLIModeError.noFakeCLI }
        case .live:
            // Codex rotates its refresh token: link auth.json, never copy it, or the real login is stranded.
            let auth = codexHome.appendingPathComponent("auth.json")
            let real = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
            if !files.fileExists(atPath: auth.path) { try files.createSymbolicLink(at: auth, withDestinationURL: real) }
            CLIExecutable.standIns.value = ["codex": .init(environment: ["CODEX_HOME": codexHome.path])]
        }
        let cloud = run.appendingPathComponent("cloud", isDirectory: true)
        try files.createDirectory(at: cloud, withIntermediateDirectories: true)
        setenv("AWS_CONFIG_FILE", cloud.appendingPathComponent("aws-config").path, 1)
        setenv("AWS_SHARED_CREDENTIALS_FILE", cloud.appendingPathComponent("aws-credentials").path, 1)
        setenv("CLOUDSDK_CONFIG", cloud.appendingPathComponent("gcloud").path, 1)
        if case .live = mode {} else { setenv("CLAUDE_CONFIG_DIR", claudeStore.path, 1) }
    }

    package func begin(storyline name: String, provider: String, folder: URL) throws {
        current = (name, folder)
        let cassette = cassettes.appendingPathComponent("\(name).\(provider).jsonl")
        switch mode {
        case .scripted:
            ScriptedWorld.shared.reset()
            ScriptedAccounts.shared.reset()
        case .process:
            guard let fakeCLI else { throw CLIModeError.noFakeCLI }
            guard FileManager.default.fileExists(atPath: cassette.path) else { throw CLIModeError.noCassette(cassette.path) }
            let claims = run.appendingPathComponent("claims-\(name)-\(provider)")
            try? FileManager.default.removeItem(at: claims)
            let environment = [
                "KORE_FAKE_CASSETTE": cassette.path, "KORE_FAKE_CLAIMS": claims.path, "CODEX_HOME": codexHome.path,
            ]
            CLIExecutable.standIns.value = [
                "claude": .init(executable: fakeCLI, environment: environment.merging(["KORE_FAKE_AS": "claude"]) { $1 }),
                "codex": .init(executable: fakeCLI, environment: environment.merging(["KORE_FAKE_AS": "codex"]) { $1 }),
            ]
        case .live(let model):
            // end() deletes live Claude's traces for the folder in the real ~/.claude: only run-scratch folders allowed.
            guard ClaudeTraces.isInside(folder, run: run) else { throw CLIModeError.outsideRun(folder.path, run.path) }
            if record {
                StdioProcess.recorder.value = try CassetteRecorder(url: cassette, work: folder, codexHome: codexHome, model: model)
            }
        }
    }

    @discardableResult
    package func end() -> [URL] {
        StdioProcess.recorder.value = nil
        defer { current = nil }
        guard case .live = mode, let folder = current?.folder else { return [] }
        return ClaudeTraces.remove(for: [folder], within: run)
    }

    func finishRun() {
        StdioProcess.recorder.value = nil
        CLIExecutable.standIns.value = [:]
        if CLIExecutable.places.value != nil { CLIExecutable.look(in: nil) }
        CLIInstaller.standIn.value = nil
        TurnChangeLog.root.value = nil
        FileRestore.root.value = nil
        FileRestore.trasher.value = nil
        UsagePaths.host.value = nil
        HandoffRecords.root.value = nil
        ArsenalRecords.root.value = nil
        HandoffWriters.standIns.value = [:]
    }
}

enum CLIModeError: LocalizedError {
    case noFakeCLI
    case noCassette(String)
    case outsideRun(String, String)

    package var errorDescription: String? {
        switch self {
        case .noFakeCLI: "process mode needs kore-fake-cli built (swift build --product kore-fake-cli)"
        case .noCassette(let path): "no cassette at \(path); record one with --live haiku --record"
        case .outsideRun(let folder, let run):
            "a live storyline runs only in a folder of its run (\(run)), not \(folder): its Claude transcripts are removed afterwards"
        }
    }
}

// A Claude session writes projects/<encoded real path>, session-env/<id> and file-history/<id> under ~/.claude.
enum ClaudeTraces {
    package static func remove(for folders: [URL], within run: URL, claudeHome: URL = defaultHome) -> [URL] {
        let files = FileManager.default
        let home = URL(fileURLWithPath: realPath(claudeHome.path))
        var removed: [URL] = []
        for folder in folders {
            guard isInside(folder, run: run) else {
                FileHandle.standardError.write(Data(
                    "kore-storylines: left Claude's traces for \(folder.path) alone: it isn't inside the run \(run.path)\n".utf8))
                continue
            }
            let project = home.appendingPathComponent("projects").appendingPathComponent(CassettePaths.encoded(realPath(folder.path)))
            guard Self.inside(project, home.appendingPathComponent("projects")), files.fileExists(atPath: project.path) else { continue }
            let sessions = ((try? files.contentsOfDirectory(atPath: project.path)) ?? [])
                .filter { $0.hasSuffix(".jsonl") }.map { String($0.dropLast(6)) }.filter(Self.isSessionId)
            for id in sessions {
                for area in ["session-env", "file-history"] {
                    let trace = home.appendingPathComponent(area).appendingPathComponent(id)
                    if Self.inside(trace, home.appendingPathComponent(area)), (try? files.removeItem(at: trace)) != nil { removed.append(trace) }
                }
            }
            if (try? files.removeItem(at: project)) != nil { removed.append(project) }
        }
        return removed
    }

    static func isInside(_ folder: URL, run: URL) -> Bool {
        guard let folder = resolved(folder.path), let run = resolved(run.path) else { return false }
        return folder.hasPrefix(run.hasSuffix("/") ? run : run + "/") && folder != run
    }

    private static func resolved(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    static var defaultHome: URL {
        ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    }

    static func inside(_ path: URL, _ parent: URL) -> Bool {
        let resolved = realPath(path.deletingLastPathComponent().path)
        return resolved == realPath(parent.path) && !path.lastPathComponent.isEmpty
            && path.lastPathComponent != "." && path.lastPathComponent != ".."
    }

    static func isSessionId(_ name: String) -> Bool {
        UUID(uuidString: name) != nil
    }

    static func realPath(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }
}

enum SessionFixtures {
    @discardableResult
    static func installClaude(_ fixture: URL, folder: URL, store: URL) throws -> String {
        let id = fixture.deletingPathExtension().lastPathComponent
        let paths = CassettePaths(work: folder)
        let project = store.appendingPathComponent("projects").appendingPathComponent(CassettePaths.encoded(ClaudeTraces.realPath(folder.path)))
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let text = try String(contentsOf: fixture, encoding: .utf8)
        try paths.restore(text).write(to: project.appendingPathComponent("\(id).jsonl"), atomically: true, encoding: .utf8)
        return id
    }

    static func installCodex(_ fixture: URL, folder: URL, codexHome: URL) throws {
        let paths = CassettePaths(work: folder, codexHome: codexHome)
        let day = codexHome.appendingPathComponent("sessions/2026/01/01")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let text = try String(contentsOf: fixture, encoding: .utf8)
        try paths.restore(text).write(to: day.appendingPathComponent(fixture.lastPathComponent), atomically: true, encoding: .utf8)
    }

    package static func scrub(_ session: URL, folder: URL, codexHome: URL? = nil) throws -> String {
        CassettePaths(work: folder, codexHome: codexHome).scrub(try String(contentsOf: session, encoding: .utf8))
    }
}
