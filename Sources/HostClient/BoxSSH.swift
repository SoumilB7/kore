import Foundation
import Synchronization

/// Every ssh (and scp, and rsync's `-e`) Kore runs to a box, built in one place: the program,
/// Kore's options for the use, the alias's own (a typed destination's user and port), then the
/// route the tailnet takes now (`SSHTailnetRoute`), then `--` and the host. The route is decided
/// afresh for each spawn, so a box whose alias names a stopped Tailscale's address is reached
/// over Kore's own tailnet as its link is (0.3.10: the sync's rsync went to the dead address
/// while the link ran on Kore's tailnet). `BoxSSHTests` keeps every caller on it.
package enum BoxSSH {
    /// The words before `--`: `program`, `options`, the alias's options, the route now. On the
    /// main actor the route comes from the status KoreNet last heard (no socket round trip).
    package static func head(_ alias: String, program: String = SSHTransport.ssh, options: [String]) -> [String] {
        [program] + SSHGuard.check(alias, program: program, options: options) + options + closed + (BoxAddress(alias)?.options ?? [])
            + (Self.route?(alias) ?? SSHTailnetRoute.options(for: alias))
    }

    /// The same, its route worked out off the main actor.
    package static func head(_ alias: String, program: String = SSHTransport.ssh, options: [String]) async -> [String] {
        let set = Self.route.map { $0(alias) }
        let now = if let set { set } else { await SSHTailnetRoute.options(forAlias: alias) }
        return [program] + SSHGuard.check(alias, program: program, options: options) + options + closed + (BoxAddress(alias)?.options ?? []) + now
    }

    /// No agent and no port forwarding on any of Kore's links, whatever the user's ssh config says
    /// for that host: a box's agents (the box's own user) could sign with the Mac's ssh-agent, or
    /// reach the Mac's ports, while a link is up. On the command line, so it beats the config.
    package static let closed = ["-o", "ForwardAgent=no", "-o", "ClearAllForwardings=yes"]

    /// Tests: the route each alias gets, in place of `SSHTailnetRoute`'s (nil: its).
    /// Read by every suite's ssh while one sets it, so it's locked; the route itself runs outside
    /// the lock.
    package static var route: (@Sendable (String) -> [String])? {
        get { given.withLock { $0 } }
        set { given.withLock { $0 = newValue } }
    }
    private static let given = Mutex<(@Sendable (String) -> [String])?>(nil)

    /// The host ssh is given: the alias, or a typed destination's host (its user and port are
    /// options in `head`).
    package static func host(_ alias: String) -> String { BoxAddress(alias)?.host ?? alias }

    /// A whole ssh command line: `head`, `--`, the host, then `rest` (the remote command).
    package static func argv(_ alias: String, program: String = SSHTransport.ssh, options: [String], _ rest: [String]) async -> [String] {
        await head(alias, program: program, options: options) + ["--", host(alias)] + rest
    }
}

/// The live suite's guard (`KORE_NO_SSH=1`): Kore never depends on SSH, only KoreNet. While it's
/// on, every ssh, scp and rsync-over-ssh to a box that `BoxSSH` builds goes nowhere: its first
/// options name a ProxyCommand that fails, so ssh ends at once with 255, as a dead SSH does
/// (the callers' own dead-SSH lines show, nothing waits on the network), whichever program the
/// caller runs. Each is noted with the flow that asked (`KORE_NO_SSH_LOG`, one JSON line each,
/// and `uses`). `ssh -G` only reads the SSH config here: let through, not noted.
package enum SSHGuard {
    /// One refused use: when, the box, the program, and the Kore frames that asked.
    package struct Use: Sendable, Equatable {
        package var alias: String
        package var program: String
        package var flow: [String]
    }

    private struct State {
        var on = ProcessInfo.processInfo.environment["KORE_NO_SSH"] == "1"
        var log = ProcessInfo.processInfo.environment["KORE_NO_SSH_LOG"]
        var uses: [Use] = []
    }
    private static let state = Mutex(State())

    /// Whether it refuses now: `KORE_NO_SSH=1`, or a test's own task (`forced`), so suites running
    /// beside it keep their ssh.
    package static var on: Bool { forced ?? state.withLock { $0.on } }

    /// A test's say, for its own task and what it starts.
    @TaskLocal package static var forced: Bool?

    /// The live suite's phases: off while it sets a box up over SSH, on for the suite.
    package static func turn(_ on: Bool) { state.withLock { $0.on = on } }

    /// Where each use is written (nil: kept in `uses` only).
    package static var log: String? {
        get { state.withLock { $0.log } }
        set { state.withLock { $0.log = newValue } }
    }

    /// The uses refused so far in this process.
    package static var uses: [Use] { state.withLock { $0.uses } }

    package static func clear() { state.withLock { $0.uses = [] } }

    /// The options that make this spawn go nowhere, noted; none while off (or for `ssh -G`).
    package static func check(_ alias: String, program: String, options: [String]) -> [String] {
        guard on, !options.contains("-G") else { return [] }
        let use = Use(alias: alias, program: (program as NSString).lastPathComponent, flow: flow(Thread.callStackSymbols))
        let path = state.withLock { state in
            state.uses.append(use)
            return state.log
        }
        if let path { write(use, to: path) }
        HostLog.note(alias, "ssh refused", "KORE_NO_SSH: " + (use.flow.first ?? "?"))
        return ["-o", "ProxyCommand=/usr/bin/false", "-o", "BatchMode=yes"]
    }

    /// The Kore frames above `BoxSSH` and this guard, demangled: the flow, nearest first, at
    /// most 12 (Swift's own frames, a task-local's say, left out).
    static func flow(_ symbols: [String]) -> [String] {
        let frames = symbols.compactMap { line -> String? in
            // "3   HostClient   0x0000…  $s10HostClient8BoxSetupV… + 120": the symbol.
            let words = line.split(separator: " ", omittingEmptySubsequences: true)
            guard words.count >= 4 else { return nil }
            let symbol = words[3...].prefix { $0 != "+" }.joined(separator: " ")
            guard symbol.hasPrefix("$s"), !symbol.hasPrefix("$ss") else { return nil }
            return demangled(symbol)
        }
        let kore = frames.filter { !$0.hasPrefix("Swift.") && !$0.contains(" in Swift.") && !$0.contains("for Swift.") && !$0.contains("(extension in Swift)") }
        return Array(kore.drop { $0.contains("HostClient.SSHGuard") || $0.contains("HostClient.BoxSSH") }.prefix(12))
    }

    static func demangled(_ symbol: String) -> String {
        guard let out = symbol.withCString({ swift_demangle($0, strlen($0), nil, nil, 0) }) else { return symbol }
        defer { free(out) }
        return String(cString: out)
    }

    private static func write(_ use: Use, to path: String) {
        let line: [String: Any] = ["at": Date().timeIntervalSince1970, "alias": use.alias, "program": use.program, "flow": use.flow]
        guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        guard let handle = FileHandle(forWritingAtPath: path) ?? {
            FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
            return FileHandle(forWritingAtPath: path)
        }() else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}

@_silgen_name("swift_demangle")
private func swift_demangle(_ name: UnsafePointer<CChar>?, _ length: Int, _ out: UnsafeMutablePointer<CChar>?, _ outLength: UnsafeMutablePointer<Int>?, _ flags: UInt32) -> UnsafeMutablePointer<CChar>?
