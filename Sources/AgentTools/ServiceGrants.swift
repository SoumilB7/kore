import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A service: a program that isn't a chat (a watcher, a cron job, a script) and may send
/// messages into chats with a pass of its own, no chat in the middle (the owner, 2026-12-05: "add
/// services which can use that command anywhere"). The same on a Mac (`kore`, through Kore.app's
/// agent socket) and on a box (`kore-host`, through its `agent.sock`):
/// - `allow <name> --service [--to <chat id>]` makes one, `revoke <name>` ends it, `grants` lists them;
/// - the program sends with `send --as <name> <chat id> "message"`.
/// Its pass is a 0600 file on the machine where it was made, read only there: no link, no KoreNet.
/// It sends, opening a closed chat first, and does nothing else.
package struct ServiceGrant: Codable, Sendable, Equatable {
    package var v = 1
    package var name: String
    package var secret: String
    /// The one chat it may send to (its id, its CLI session's id, or the start of either), or nil
    /// for any chat.
    package var to: String?
    package var created: Int

    package init(name: String, secret: String, to: String?, created: Int) {
        self.name = name
        self.secret = secret
        self.to = to
        self.created = created
    }

    /// A chat known by `ids` (its id, its CLI session's) is one this grant may send to.
    package func reaches(_ ids: [String?]) -> Bool {
        guard let to = to?.lowercased() else { return true }
        return ids.contains { $0.map { $0.lowercased().hasPrefix(to) } ?? false }
    }

    /// Letters, digits and `._-`, up to 64, not starting with a dot: a name that is a file name.
    package static func validName(_ name: String) -> Bool {
        (1...64).contains(name.count) && !name.hasPrefix(".")
            && name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    /// A chat's id as `--to` takes it: 8 to 36 of its hex digits and dashes, never a title.
    package static func validTo(_ ref: String) -> Bool {
        (8...36).contains(ref.count) && ref.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdefABCDEF-").contains($0) }
    }

    /// Compared in constant time.
    package static func same(_ a: String, _ b: String) -> Bool {
        let (x, y) = (Array(a.utf8), Array(b.utf8))
        guard x.count == y.count, !x.isEmpty else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// The services of one machine: a folder (0700) of one file each (0600), read again on every
/// send, so a `revoke` takes effect at the next one.
package struct ServiceGrantStore: Sendable {
    package let folder: URL

    package init(folder: URL) { self.folder = folder }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name + ".json") }

    package func load(_ name: String) -> ServiceGrant? {
        guard ServiceGrant.validName(name), let data = try? Data(contentsOf: file(name)) else { return nil }
        return try? JSONDecoder().decode(ServiceGrant.self, from: data)
    }

    /// The grant a send proved with `secret`, as its file says now: nil once it's revoked or made
    /// again (a new secret).
    package func current(_ name: String, secret: String) -> ServiceGrant? {
        guard let now = load(name), ServiceGrant.same(now.secret, secret) else { return nil }
        return now
    }

    package func all() -> [ServiceGrant] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted().compactMap(load)
    }

    /// A new grant with a fresh secret, replacing one of the same name.
    @discardableResult
    package func allow(_ name: String, to: String?, now: Date = Date()) throws -> ServiceGrant {
        guard ServiceGrant.validName(name) else { throw ServiceGrantError.badName }
        if let to, !ServiceGrant.validTo(to) { throw ServiceGrantError.badChat }
        let grant = ServiceGrant(name: name, secret: Self.secret(), to: to?.lowercased(), created: Int(now.timeIntervalSince1970))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try store(encoder.encode(grant), to: file(name))
        return grant
    }

    /// Whether there was one.
    @discardableResult
    package func revoke(_ name: String) -> Bool {
        guard ServiceGrant.validName(name) else { return false }
        return (try? FileManager.default.removeItem(at: file(name))) != nil
    }

    /// 32 random bytes as hex.
    static func secret() -> String {
        var random = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &random)) }.joined()
    }

    /// Written whole, 0600 from its first byte, in a 0700 folder; then renamed into place.
    private func store(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(folder.path, 0o700)
        let temp = folder.appendingPathComponent(".\(url.lastPathComponent).\(getpid())")
        unlink(temp.path)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ServiceGrantError.unwritable(folder.path) }
        let written = data.withUnsafeBytes { raw in write(fd, raw.baseAddress, raw.count) }
        close(fd)
        guard written == data.count, rename(temp.path, url.path) == 0 else {
            unlink(temp.path)
            throw ServiceGrantError.unwritable(folder.path)
        }
    }
}

package enum ServiceGrantError: Error, CustomStringConvertible {
    case badName, badChat
    case unwritable(String)
    package var description: String {
        switch self {
        case .badName: "A service's name is letters, digits and ._- (up to 64)."
        case .badChat: "--to takes a chat's id or its session's (8 or more of its characters), never a title."
        case .unwritable(let path): "Couldn't write the service's pass in \(path)."
        }
    }
}

/// `allow <name> --service [--to <chat id>]`, `revoke <name>` and `grants` for services, in the
/// same words on a Mac (`kore`) and a box (`kore-host`).
package enum ServiceCommands {
    /// What a service's `send --as` runs as, after the command's name (`kore`, `kore-host kore`).
    package static func usage(_ tool: String) -> String {
        """
        \(tool) allow <name> --service [--to <chat id>]   a service: a program that sends messages into chats
        \(tool) revoke <name>                             ends a service (or a grant)
        \(tool) grants                                    lists them
        """
    }

    /// Run inside a chat (its shell or its agent): a service is the owner's to make.
    package static let inChatLine = "A service is yours to make: run this in your own terminal, not in a chat."

    /// `allow <name> --service [--to <chat id>]`: `sendWith` is the line a program sends with.
    package static func allow(_ arguments: [String], _ store: ServiceGrantStore, inChat: Bool, taken: (String) -> Bool = { _ in false }, sendWith: String) -> Int32 {
        guard !inChat else { return Reads.fail(inChatLine, code: 2) }
        let rest = arguments.filter { $0 != "--service" }
        var to: String?
        var names: [String] = []
        var at = 0
        while at < rest.count {
            if rest[at] == "--to" {
                guard at + 1 < rest.count else { return Reads.fail("--to takes a chat's id", code: 2) }
                to = rest[at + 1]
                at += 2
            } else {
                names.append(rest[at])
                at += 1
            }
        }
        guard names.count == 1, let name = names.first else { return Reads.fail("allow <name> --service [--to <chat id>]", code: 2) }
        if taken(name) { return Reads.fail("A grant is named \(name) already: pick another name for the service.", code: 2) }
        let replacing = store.load(name) != nil
        do {
            let grant = try store.allow(name, to: to)
            print("allowed service \(grant.name): sends to \(grant.to.map { "chat \($0)" } ?? "any chat")"
                + (replacing ? " (a new pass: the old one no longer sends)" : ""))
            print("it sends with: \(sendWith) send --as \(grant.name) <chat id> \"message\"")
            return 0
        } catch {
            return Reads.fail("\(error)", code: 2)
        }
    }

    /// `revoke <name>`: a service's; `other` revokes any other grant of that name (a box's link grants).
    package static func revoke(_ name: String, _ store: ServiceGrantStore, inChat: Bool, other: (String) -> Bool = { _ in false }) -> Int32 {
        guard !inChat else { return Reads.fail(inChatLine, code: 2) }
        guard store.revoke(name) || other(name) else { return Reads.fail("no grant named \(name)", code: 1) }
        print("revoked \(name)")
        return 0
    }

    /// `grants`: one line a service, after any others the machine prints.
    package static func lines(_ store: ServiceGrantStore) -> [String] {
        store.all().map { "\($0.name)\tservice\t\($0.to.map { "to \($0)" } ?? "any chat")" }
    }
}
