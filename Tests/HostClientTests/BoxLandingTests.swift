import Foundation
import KoreCore
import Testing

@testable import HostClient

/// What lands from a box (audit L2, L4): rsync makes no link out of the tree and no special file,
/// the landed tree is looked at again with lstat, and what's left is quarantined. A real rsync,
/// folder to folder, as a box's sender would serve them.
@Suite("what lands from a box")
struct BoxLandingTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("kore-landing-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("box/project", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("tools"), withIntermediateDirectories: true)
        try Data("print('hi')\n".utf8).write(to: source.appendingPathComponent("run.py"))
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: source.appendingPathComponent("tools/go.command"))
        // Inside: kept. Out to the Mac's keys, absolute and relative: never made.
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("again.py").path, withDestinationPath: "run.py")
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("keys").path, withDestinationPath: NSHomeDirectory() + "/.ssh")
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("tools/up").path, withDestinationPath: "../../../outside")
        #expect(mkfifo(source.appendingPathComponent("pipe").path, 0o600) == 0)
    }

    private func rsync(_ extra: [String]) throws -> URL {
        let landing = root.appendingPathComponent("mac/landing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: landing.deletingLastPathComponent(), withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
        process.arguments = ["-a", "--partial"] + extra + [root.path + "/box/project/", landing.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return landing
    }

    private func kinds(_ landing: URL) -> [String: String] {
        var found: [String: String] = [:]
        for name in ["run.py", "again.py", "keys", "tools/go.command", "tools/up", "pipe"] {
            var info = stat()
            guard lstat(landing.appendingPathComponent(name).path, &info) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFREG: found[name] = "file"
            case S_IFLNK: found[name] = "link"
            case S_IFIFO: found[name] = "fifo"
            default: found[name] = "other"
            }
        }
        return found
    }

    @Test func aCopyBringsNoLinkOutAndNoSpecialFile() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let landing = try rsync(BoxLanding.rsyncSafety)
        let removed = BoxLanding.secure(landing.path)
        #expect(kinds(landing) == ["run.py": "file", "again.py": "link", "tools/go.command": "file"])
        #expect(removed.isEmpty)
        for name in ["run.py", "tools/go.command", "tools", ""] {
            #expect(BoxLanding.isQuarantined(landing.appendingPathComponent(name).path), "\(name) not quarantined")
        }
    }

    @Test func whatAnOlderCopyLeftIsCleanedByTheLook() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        // rsync without the options (as before): the links out and the FIFO land; the look removes them.
        let landing = try rsync([])
        #expect(kinds(landing)["keys"] == "link" && kinds(landing)["pipe"] == "fifo")
        let removed = BoxLanding.secure(landing.path)
        #expect(Set(removed) == ["keys", "tools/up", "pipe"])
        #expect(kinds(landing) == ["run.py": "file", "again.py": "link", "tools/go.command": "file"])
    }

    /// A sync round's pull (`HostSync.carry`): a box swapped a listed file for a FIFO and a link
    /// out; neither is made, and each file it brings and each folder it makes is quarantined.
    /// The Mac folder and its own file aren't.
    @Test func aSyncPullIsQuarantined() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let mac = root.appendingPathComponent("mac/synced", isDirectory: true)
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: mac.appendingPathComponent("mine.txt"))
        let list = root.appendingPathComponent("pull.txt")
        try Data("run.py\ntools/go.command\npipe\nkeys\n".utf8).write(to: list)
        let names = BoxLanding.listed(list)
        let made = BoxLanding.missingFolders(names, under: mac)
        #expect(names == ["run.py", "tools/go.command", "pipe", "keys"] && made == ["tools"])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
        process.arguments = ["-a"] + BoxLanding.rsyncSafety + ["--files-from=" + list.path, root.path + "/box/project/", mac.path + "/"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        BoxLanding.quarantine(pulled: names, folders: made, under: mac)
        #expect(kinds(mac) == ["run.py": "file", "tools/go.command": "file"])
        for path in ["run.py", "tools", "tools/go.command"] { #expect(BoxLanding.isQuarantined(mac.appendingPathComponent(path).path), "\(path)") }
        #expect(!BoxLanding.isQuarantined(mac.path) && !BoxLanding.isQuarantined(mac.appendingPathComponent("mine.txt").path))
    }
}
