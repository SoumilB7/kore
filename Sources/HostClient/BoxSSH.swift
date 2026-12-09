import Foundation
import Synchronization

package enum BoxSSH {
    package static func head(_ alias: String, program: String = SSHTransport.ssh, options: [String]) -> [String] {
        [program] + SSHGuard.check(alias, program: program, options: options) + options + closed + (BoxAddress(alias)?.options ?? [])
            + (Self.route?(alias) ?? SSHTailnetRoute.options(for: alias))
    }

    package static func head(_ alias: String, program: String = SSHTransport.ssh, options: [String]) async -> [String] {
        let set = Self.route.map { $0(alias) }
        let now = if let set { set } else { await SSHTailnetRoute.options(forAlias: alias) }
        return [program] + SSHGuard.check(alias, program: program, options: options) + options + closed + (BoxAddress(alias)?.options ?? []) + now
    }

    // Set on the command line so it beats ssh config: a box could otherwise use the Mac's ssh-agent or ports.
    package static let closed = ["-o", "ForwardAgent=no", "-o", "ClearAllForwardings=yes"]

    package static var route: (@Sendable (String) -> [String])? {
        get { given.withLock { $0 } }
        set { given.withLock { $0 = newValue } }
    }
    private static let given = Mutex<(@Sendable (String) -> [String])?>(nil)

    package static func host(_ alias: String) -> String { BoxAddress(alias)?.host ?? alias }

    package static func argv(_ alias: String, program: String = SSHTransport.ssh, options: [String], _ rest: [String]) async -> [String] {
        await head(alias, program: program, options: options) + ["--", host(alias)] + rest
    }
}

package enum SSHGuard {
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

    package static var on: Bool { forced ?? state.withLock { $0.on } }

    @TaskLocal package static var forced: Bool?

    package static func turn(_ on: Bool) { state.withLock { $0.on = on } }

    package static var log: String? {
        get { state.withLock { $0.log } }
        set { state.withLock { $0.log = newValue } }
    }

    package static var uses: [Use] { state.withLock { $0.uses } }

    package static func clear() { state.withLock { $0.uses = [] } }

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

    static func flow(_ symbols: [String]) -> [String] {
        let frames = symbols.compactMap { line -> String? in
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
