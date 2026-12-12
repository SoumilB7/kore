import Foundation

package enum BoxHostKey {
    package struct Offer: Equatable, Sendable {
        package var ssh: String
        package var fingerprints: [String]
        package var lines: [String]
        package var command: String
        package var moved = false
        package var setUp = false

        package init(ssh: String, fingerprints: [String], lines: [String], command: String, moved: Bool = false, setUp: Bool = false) {
            self.ssh = ssh
            self.fingerprints = fingerprints
            self.lines = lines
            self.command = command
            self.moved = moved
            self.setUp = setUp
        }

        package var line: String {
            let key = fingerprints.first ?? "a key Kore couldn't read"
            return (moved ? "\(ssh) now points at a new address · " : "\(ssh)'s host key is new · ") + key
        }
    }

    package static let keygen = "/usr/bin/ssh-keygen"

    package static func scan(_ alias: String, shell: BoxShell, keygen: String = keygen) async -> (fingerprints: [String], lines: [String])? {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kore-hostkey-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: scratch) }
        guard FileManager.default.createFile(atPath: scratch.path, contents: Data()) else { return nil }
        let options = [
            "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new", "-o", "UserKnownHostsFile=" + scratch.path,
            "-o", "GlobalKnownHostsFile=/dev/null", "-o", "UpdateHostKeys=no", "-o", "PreferredAuthentications=none",
        ]
        _ = await BoxShell.process(shell.ssh, Array(await BoxSSH.argv(alias, program: shell.ssh, options: options, ["exit 0"]).dropFirst()), limit: shell.reach)
        let written = (try? String(contentsOf: scratch, encoding: .utf8)) ?? ""
        let lines = written.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !lines.isEmpty else { return nil }
        let printed = await BoxShell.process(keygen, ["-l", "-f", scratch.path])
        let fingerprints = fingerprints(printed.output)
        guard printed.ok, !fingerprints.isEmpty else { return nil }
        return (fingerprints, lines)
    }

    package static func fingerprints(_ output: String) -> [String] {
        var out: [String] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ").map(String.init)
            guard let print = words.first(where: { $0.hasPrefix("SHA256:") }) else { continue }
            let type = words.last.flatMap { $0.hasPrefix("(") && $0.hasSuffix(")") ? String($0.dropFirst().dropLast()) : nil }
            let shown = (type.map { $0 + " " } ?? "") + print
            if !out.contains(shown) { out.append(shown) }
        }
        return out
    }

    // With HashKnownHosts ssh re-salts host names each write; @revoked/@cert-authority lines are not host keys.
    package static func keys(_ lines: [String]) -> Set<String> {
        Set(lines.compactMap { line in
            let words = line.split(whereSeparator: \.isWhitespace)
            guard words.count >= 3, !line.hasPrefix("#"), !line.hasPrefix("@") else { return nil }
            return words[1] + " " + words[2]
        })
    }

    package static func known(_ alias: String, shell: BoxShell, file: String? = nil, keygen: String = keygen) async -> Set<String> {
        let said = await BoxShell.process(shell.ssh, Array(await BoxSSH.argv(alias, program: shell.ssh, options: ["-G"], []).dropFirst()))
        guard said.ok, let name = knownHostsName(config: said.output) else { return [] }
        let found = await BoxShell.process(keygen, ["-F", name, "-f", file ?? knownHostsFile(config: said.output, home: NSHomeDirectory())])
        return found.ok ? keys(found.output.split(whereSeparator: \.isNewline).map(String.init)) : []
    }

    static func knownHostsName(config: String) -> String? {
        var said: [String: String] = [:]
        for line in config.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ").map(String.init)
            if words.count >= 2, said[words[0].lowercased()] == nil { said[words[0].lowercased()] = words[1] }
        }
        if let alias = said["hostkeyalias"], alias.lowercased() != "none" { return alias }
        guard let host = said["hostname"] else { return nil }
        guard let port = said["port"], port != "22" else { return host }
        return "[\(host)]:\(port)"
    }

    package enum Against: Equatable, Sendable { case unknown, same, different }

    package static func against(_ before: Set<String>, _ lines: [String]) -> Against {
        guard !before.isEmpty else { return .unknown }
        let now = keys(lines)
        return !now.isEmpty && now.isSubset(of: before) ? .same : .different
    }

    static func differentLine(_ ssh: String, _ fingerprints: [String]) -> String {
        "This could be an attack: \(ssh) shows a different key than before, so Kore won't trust it · check with the box · "
            + (fingerprints.first ?? "a key Kore couldn't read")
    }

    static func knownHostsFile(_ alias: String, shell: BoxShell, home: String = NSHomeDirectory()) async -> String {
        let address = BoxAddress(alias)
        let said = await BoxShell.process(shell.ssh, ["-G"] + (address?.options ?? []) + ["--", address?.host ?? alias], limit: shell.reach)
        return knownHostsFile(config: said.ok ? said.output : "", home: home)
    }

    static func knownHostsFile(config: String, home: String) -> String {
        let fallback = home + "/.ssh/known_hosts"
        for line in config.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ").map(String.init)
            guard words.first?.lowercased() == "userknownhostsfile", let first = words.dropFirst().first else { continue }
            if first == "/dev/null" || first.lowercased() == "none" { return fallback }
            if first.hasPrefix("~/") { return home + first.dropFirst() }
            return first.hasPrefix("/") ? first : fallback
        }
        return fallback
    }

    package enum Refusal: Error, Equatable, Sendable {
        case changed
        case unreachable
        case unwritable(String)
    }

    // Re-scan before trusting: add the key only if the box still shows the one the user saw.
    package static func trust(_ offer: Offer, shell: BoxShell, file: String, keygen: String = keygen) async -> Refusal? {
        guard let now = await scan(offer.ssh, shell: shell, keygen: keygen) else { return .unreachable }
        guard Set(now.fingerprints) == Set(offer.fingerprints), keys(now.lines) == keys(offer.lines), !keys(now.lines).isEmpty else { return .changed }
        let url = URL(fileURLWithPath: file)
        let manager = FileManager.default
        do {
            let folder = url.deletingLastPathComponent()
            if !manager.fileExists(atPath: folder.path) {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            if !manager.fileExists(atPath: url.path) {
                guard manager.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else { return .unwritable(file) }
            }
            let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let adding = now.lines.filter { !existing.contains($0) }
            guard !adding.isEmpty else { return nil }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            let lead = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
            try handle.write(contentsOf: Data((lead + adding.joined(separator: "\n") + "\n").utf8))
            return nil
        } catch {
            return .unwritable(file)
        }
    }
}
