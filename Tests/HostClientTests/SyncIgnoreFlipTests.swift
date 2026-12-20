import Foundation
@testable import HostClient
@testable import KoreCore
import Testing

@MainActor
@Suite("sync leaves what git ignores alone on both sides", .serialized, .timeLimit(.minutes(2)))
struct SyncIgnoreFlipTests {
    func write(_ base: URL, _ path: String, _ text: String) throws {
        let url = base.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func read(_ base: URL, _ path: String) -> String? { try? String(contentsOf: base.appendingPathComponent(path), encoding: .utf8) }

    func git(_ folder: URL, _ env: [String: String], _ args: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", folder.path] + args
        process.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "git \(args)")
    }

    @Test func aFlipLeavesEachSidesIgnoredFilesAlone() async throws {
        let rig = try SyncFlapTests.Rig(files: 4)
        defer { rig.finish() }
        let home = rig.box.root.appendingPathComponent("githome")
        let env = ["HOME": home.path, "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path, "GIT_CONFIG_NOSYSTEM": "1"]
        rig.box.host.sessionEnv.merge(env) { $1 }
        let (box, mac) = (rig.box.folder, rig.mac)
        let boxOwn = ["node_modules/box-only.js", "venv/lib/site.py", "a.secret"], macOwn = ["node_modules/mac-only.js", "target/debug/app", "b.secret"]
        for path in boxOwn + ["node_modules/keep/index.js"] { try write(box, path, "box \(path)\n") }
        for path in macOwn { try write(mac, path, "mac \(path)\n") }
        try git(box, env, "init", "-q")
        try write(box, ".git/info/exclude", "*.secret\n")
        try git(box, env, "add", "-f", "node_modules/keep/index.js")
        rig.sync.chatsBehind = { false }
        await rig.link()
        #expect(read(mac, "node_modules/keep/index.js") == "box node_modules/keep/index.js\n", "a tracked file syncs out of a skipped folder: \(rig.state)")
        #expect(read(mac, ".git/info/exclude") == nil)

        let moves = ChatMoves(connection: rig.connection, box: SyncBox.via("/usr/bin/false", alias: rig.connection.alias, base: nil))
        for way in ["to the Mac", "back to the box"] {
            #expect(await moves.flush(folder: box.path, sync: rig.sync, wait: 30), "\(way): \(rig.state)")
            for path in boxOwn { #expect(read(box, path)?.hasPrefix("box") == true && read(mac, path) == nil, "\(way): \(path)") }
            for path in macOwn { #expect(read(mac, path)?.hasPrefix("mac") == true && read(box, path) == nil, "\(way): \(path)") }
            for path in boxOwn { try write(box, path, "box \(path) after \(way)\n") }
            for path in macOwn { try write(mac, path, "mac \(path) after \(way)\n") }
            try write(mac, "src/\(way.count).txt", way)
            await rig.settle()
            #expect(await until { read(box, "src/\(way.count).txt") == way }, "what isn't ignored still syncs: \(rig.state)")
        }
        for path in boxOwn { #expect(read(box, path) == "box \(path) after back to the box\n" && read(mac, path) == nil) }
        for path in macOwn { #expect(read(mac, path) == "mac \(path) after back to the box\n" && read(box, path) == nil) }

        let saved = HostSync.gitFile(HostSync.files(rig.sync.pair, root: rig.box.root.appendingPathComponent("cache")).manifest)
        let facts = try JSONDecoder().decode(SyncGitFacts.self, from: Data(contentsOf: saved))
        #expect(facts.tracked == ["node_modules/keep/index.js"] && facts.rules[""]?.contains("*.secret") == true, "kept for a watch taken up later")
    }
}
