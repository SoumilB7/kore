// korenet-live's way into the box for setup and restore. Each admin step is a plain sh file in
// $KORE_LIVE_HOME/admin (one step a line, its read-only checks echoed as key=value), run there by
// this harness's own ssh over the LAN (Kore-main, 2026-11-29: box chats on 0.3.10 can't be the
// route), never by Kore's BoxSSH: SSHGuard stays on for everything Kore does. What it printed is
// kept as <name>.out beside it. Files reach the box by Kore's own copy (FileCarry, over a kore pipe).
#if os(macOS)
import Foundation
import HostClient

@MainActor
final class Admin {
    let folder: URL
    let run: String
    private(set) var asked: [String] = []

    init(folder: URL, run: String) {
        self.folder = folder
        self.run = run
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // A run before's steps and answers: kept aside, never read as this run's.
        let old = folder.appendingPathComponent("before", isDirectory: true)
        try? fm.removeItem(at: old)
        try? fm.createDirectory(at: old, withIntermediateDirectories: true)
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".sh") || name.hasSuffix(".out") {
            try? fm.moveItem(at: folder.appendingPathComponent(name), to: old.appendingPathComponent(name))
        }
    }

    /// `lines` run on the box, in order: what they printed (`<name>.out`), or why not.
    func run(_ name: String, _ purpose: String, _ lines: [String], within: Double = 300) async -> Ran {
        let script = folder.appendingPathComponent(name + ".sh"), out = folder.appendingPathComponent(name + ".out")
        try? FileManager.default.removeItem(at: out)
        let text = "#!/bin/sh\n# korenet-live \(run): \(purpose)\n# Run on \(boxName) in \(boxFolder), each line in order; what it prints goes to \(name).out here.\n"
            + lines.joined(separator: "\n") + "\n"
        do { try text.write(to: script, atomically: true, encoding: .utf8) } catch { return Ran(status: 2, out: "\(error)") }
        asked.append(name)
        say("admin \(name).sh: running over the LAN")
        let ran = await adminSSH(script, within: within)
        try? (ran.out + (ran.ok ? "" : "\n[exit \(ran.status)]\n")).write(to: out, atomically: true, encoding: .utf8)
        guard ran.ok else { return Ran(status: ran.status, out: ran.out) }
        let said = ran.out
        say("admin \(name): " + said.split(separator: "\n").suffix(30).joined(separator: " | "))
        return Ran(status: 0, out: said)
    }
}

/// The harness's own ssh (not Kore's), the script on its stdin: `sh -s` there.
func adminSSH(_ script: URL, within: Double) async -> Ran {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = ["-o", "ProxyCommand=none", "-o", "HostName=" + adminHost, "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", adminAlias, "sh -s"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            guard let input = FileHandle(forReadingAtPath: script.path) else { return continuation.resume(returning: Ran(status: 2, out: "can't read \(script.path)")) }
            process.standardInput = input
            do { try process.run() } catch { return continuation.resume(returning: Ran(status: 127, out: "\(error)")) }
            let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + within, execute: timer)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timer.cancel()
            try? input.close()
            continuation.resume(returning: Ran(status: process.terminationStatus, out: String(decoding: data, as: UTF8.self)))
        }
    }
}

/// `key=value` as a step echoed it anywhere on a line, the last one.
func echoed(_ key: String, _ out: String) -> String? {
    for line in out.split(separator: "\n").reversed() {
        guard let range = line.range(of: key + "=") else { continue }
        if range.lowerBound != line.startIndex, let before = line[..<range.lowerBound].last, before.isLetter || before.isNumber { continue }
        return String(line[range.upperBound...].prefix { !$0.isWhitespace && $0 != "`" && $0 != "|" })
    }
    return nil
}

/// A file into a folder on the box over KoreNet: Kore's own copy (FileCarry), the bytes over a
/// kore pipe; any SSH it'd start instead the guard refuses and notes.
@MainActor
func copyToBox(_ live: Live, _ key: String, _ file: URL, into path: String) async -> Ran {
    guard let link = live.link(key) else { return Ran(status: 2, out: "no link") }
    guard let ssh = SyncBox.box(link), ssh.overPipe else { return Ran(status: 2, out: "not over a pipe: " + (SyncBox.box(link)?.noWay ?? live.describe(key))) }
    let carry = FileCarry(
        items: [CarryItem(source: .mac(file.path), replace: true)], into: .box(alias: key, path: path), move: false,
        boxes: [key: CarryBox(alias: key, files: link, ssh: ssh)])
    let outcome = await carry.run()
    if let failure = outcome.failure { return Ran(status: 1, out: failure) }
    return outcome.landed.isEmpty ? Ran(status: 1, out: "nothing landed") : Ran(status: 0, out: outcome.landed.map(\.path).joined(separator: " "))
}
#endif
