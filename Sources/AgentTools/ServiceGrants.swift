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
/// - `allow <name> --service [--to <chat id>] [--from <program>]` asks the owner: an Allow card on
///   the Mac (or the phone), and only that makes one or gives it a new pass (2026-12-06);
/// - `revoke <name>` ends it, there, at once; `grants` lists them;
/// - the program sends with `send --as <name> <chat id> "message"`.
/// Its pass is a 0600 file on the machine it was made for, read only there: no link, no KoreNet.
/// The file also holds the owner device's signature over what was allowed (`ServiceApproval`):
/// a file without a good one is ignored. It sends, opening a closed chat first, and nothing else.
package struct ServiceGrant: Codable, Sendable, Equatable {
    package var v = 2
    package var name: String
    /// The pass. Only its hash is signed.
    package var secret: String
    /// The one chat it may send to, resolved when it was allowed (a box chat's id, a Mac chat's CLI
    /// session id), matched exactly; nil: any chat.
    package var to: String?
    /// That chat's title then, for lists and the card.
    package var toTitle: String?
    /// The program it sends from (`ServiceCaller`): a full path, or on Linux a systemd unit.
    package var from: String?
    /// The device it works on.
    package var machine: String
    package var passHash: String
    package var created: Int
    /// The owner device that allowed it, and its signature (DER, base64).
    package var by: String
    package var signature: String

    package init(
        name: String, secret: String, to: String?, toTitle: String? = nil, from: String? = nil, machine: String, passHash: String, created: Int, by: String,
        signature: String
    ) {
        (self.name, self.secret, self.to, self.toTitle, self.from) = (name, secret, to, toTitle, from)
        (self.machine, self.passHash, self.created, self.by, self.signature) = (machine, passHash, created, by, signature)
    }

    /// A chat known by `ids` (its id, its CLI session's) is one this grant may send to: exactly.
    package func reaches(_ ids: [String?]) -> Bool {
        guard let to = to?.lowercased() else { return true }
        return ids.contains { $0?.lowercased() == to }
    }

    /// Where it sends, for a list: "any chat", or the chat's title and id.
    package var toLine: String {
        guard let to else { return "any chat" }
        return toTitle.map { "\u{201C}\($0)\u{201D} (\(ShortID.of(to)))" } ?? "chat \(ShortID.of(to))"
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

    /// `--from`: a program's full path, or a systemd unit's name (`slack-watch.service`).
    package static func validFrom(_ from: String) -> Bool {
        guard (2...1024).contains(from.utf8.count), !from.contains("\n"), !from.contains("\0") else { return false }
        if from.hasPrefix("/") { return !from.hasSuffix("/") }
        return isUnit(from)
    }

    /// A systemd unit's name: `<name>.service` or `<name>.scope`.
    package static func isUnit(_ from: String) -> Bool {
        (from.hasSuffix(".service") || from.hasSuffix(".scope")) && from.count <= 256
            && from.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ":_.@-\\".unicodeScalars.contains($0)) }
    }

    /// Compared in constant time.
    package static func same(_ a: String, _ b: String) -> Bool {
        let (x, y) = (Array(a.utf8), Array(b.utf8))
        guard x.count == y.count, !x.isEmpty else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// What `allow <name> --service` asks for: its machine resolves `to` to one chat and shows the
/// owner the card.
package struct ServiceRequest: Codable, Sendable, Equatable {
    package var name: String
    package var to: String?
    package var from: String?

    package init(name: String, to: String?, from: String?) {
        (self.name, self.to, self.from) = (name, to, from)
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

    package func all() -> [ServiceGrant] { names().compactMap(load) }

    /// The names of every file in the folder, read or not (a list shows those it ignores).
    package func names() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.map { String($0.dropLast(5)) }.sorted()
    }

    /// How many there are.
    package var count: Int { names().count }

    /// Kept, replacing one of the same name: only once its approval is in. The pass it replaces
    /// is revoked for good (`revoked`).
    package func save(_ grant: ServiceGrant) throws {
        guard ServiceGrant.validName(grant.name) else { throw ServiceGrantError.badName }
        if let old = load(grant.name), old.passHash != grant.passHash { try tombstone(old) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try store(encoder.encode(grant), to: file(grant.name))
    }

    /// Whether there was one. Its pass is revoked for good first (`revoked`): a copy of the file
    /// put back sends nothing.
    @discardableResult
    package func revoke(_ name: String) -> Bool {
        guard ServiceGrant.validName(name) else { return false }
        if let grant = load(name) { try? tombstone(grant) }
        return (try? FileManager.default.removeItem(at: file(name))) != nil
    }

    /// The passes revoked or replaced here, by their hash (`.revoked`, 0600): checked at every
    /// send. The newest `revokedMost` are kept.
    package func revoked() -> Set<String> {
        guard let data = try? Data(contentsOf: revokedFile), let hashes = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(hashes)
    }

    package static let revokedMost = 1024
    private var revokedFile: URL { folder.appendingPathComponent(".revoked") }
    private var floorsFile: URL { folder.appendingPathComponent(".floors") }

    /// Whether `grant` was revoked or replaced here: its pass in `.revoked`, or made (`created`,
    /// signed) before the newest pass of its name that was (`.floors`, one time a name, outliving
    /// `revokedMost`), so a file put back from an old backup sends nothing either.
    package func isRevoked(_ grant: ServiceGrant) -> Bool {
        if revoked().contains(grant.passHash) { return true }
        guard let floor = floors()[grant.name] else { return false }
        return grant.created < floor
    }

    /// Per name, when its newest revoked or replaced pass was made (Unix seconds).
    package func floors() -> [String: Int] {
        guard let data = try? Data(contentsOf: floorsFile) else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    /// The most names `.floors` keeps (the newest); far beyond `ServiceLimits.most` services.
    package static let floorsMost = 4096

    private func tombstone(_ grant: ServiceGrant) throws {
        let hash = grant.passHash
        guard !hash.isEmpty else { return }
        var hashes = (try? Data(contentsOf: revokedFile)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        if !hashes.contains(hash) {
            hashes.append(hash)
            try store(JSONEncoder().encode(Array(hashes.suffix(Self.revokedMost))), to: revokedFile)
        }
        let made = grant.created
        var floors = floors()
        guard made > floors[grant.name] ?? .min else { return }
        floors[grant.name] = made
        if floors.count > Self.floorsMost {
            for (name, _) in floors.sorted(by: { $0.value < $1.value }).prefix(floors.count - Self.floorsMost) { floors[name] = nil }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try store(encoder.encode(floors), to: floorsFile)
    }

    /// 32 random bytes as hex.
    package static func secret() -> String {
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
    /// A refusal in words, with the exit code it ends with.
    package struct Said: Error, Equatable, Sendable {
        package let message: String
        package let code: Int32
        package init(_ message: String, code: Int32 = 2) { (self.message, self.code) = (message, code) }
    }

    case badName, badChat, badFrom
    case unwritable(String)
    package var description: String {
        switch self {
        case .badName: "A service's name is letters, digits and ._- (up to 64)."
        case .badChat: "--to takes a chat's id or its session's (8 or more of its characters), never a title."
        case .badFrom: "--from takes the program's full path (or, on Linux, its systemd unit: name.service)."
        case .unwritable(let path): "Couldn't write the service's pass in \(path)."
        }
    }
}

/// `allow <name> --service [--to <chat id>] [--from <program>]`, `revoke <name>` and `grants` for
/// services, in the same words on a Mac (`kore`) and a box (`kore-host`).
package enum ServiceCommands {
    /// What a service's `send --as` runs as, after the command's name (`kore`, `kore-host kore`).
    package static func usage(_ tool: String) -> String {
        """
        \(tool) allow <name> --service [--to <chat id>] [--from <program>]
                                     a service: a program that sends messages into chats, once you Allow it
        \(tool) revoke <name>                             ends a service (or a grant)
        \(tool) grants                                    lists them
        """
    }

    /// Run inside a chat (its shell or its agent): a service is the owner's to make.
    package static let inChatLine = "A service is yours to make: run this in your own terminal, not in a chat."

    /// `allow`'s words: the request, or why they don't make one.
    package static func request(_ arguments: [String]) -> Result<ServiceRequest, ServiceGrantError.Said> {
        let rest = arguments.filter { $0 != "--service" }
        var to: String?
        var from: String?
        var names: [String] = []
        var at = 0
        while at < rest.count {
            if rest[at] == "--to" || rest[at] == "--from" {
                guard at + 1 < rest.count else { return .failure(.init(rest[at] == "--to" ? "--to takes a chat's id" : "--from takes a program's full path")) }
                if rest[at] == "--to" { to = rest[at + 1] } else { from = rest[at + 1] }
                at += 2
            } else {
                names.append(rest[at])
                at += 1
            }
        }
        guard names.count == 1, let name = names.first else { return .failure(.init("allow <name> --service [--to <chat id>] [--from <program>]")) }
        guard ServiceGrant.validName(name) else { return .failure(.init(ServiceGrantError.badName.description)) }
        if let to, !ServiceGrant.validTo(to) { return .failure(.init(ServiceGrantError.badChat.description)) }
        if let from, !ServiceGrant.validFrom(from) { return .failure(.init(ServiceGrantError.badFrom.description)) }
        return .success(ServiceRequest(name: name, to: to?.lowercased(), from: from))
    }

    /// `allow <name> --service …`: `ask` takes the request to the machine, which shows the owner
    /// the card and keeps the pass once allowed; its answer, or why not. `sendWith` is the line a
    /// program sends with.
    package static func allow(_ arguments: [String], inChat: Bool, sendWith: String, ask: (ServiceRequest) -> Result<String, ServiceGrantError.Said>) -> Int32 {
        guard !inChat else { return Reads.fail(inChatLine, code: 2) }
        let request: ServiceRequest
        switch Self.request(arguments) {
        case .failure(let said): return Reads.fail(said.message, code: 2)
        case .success(let made): request = made
        }
        print("Asking you to allow it: Allow on the card on your Mac (or phone)…")
        switch ask(request) {
        case .failure(let said):
            return Reads.fail(said.message, code: said.code)
        case .success(let line):
            print(line)
            print("it sends with: \(sendWith) send --as \(request.name) <chat id> \"message\"")
            return 0
        }
    }

    /// `revoke <name>`: a service's; `other` revokes any other grant of that name (a box's link grants).
    package static func revoke(_ name: String, _ store: ServiceGrantStore, inChat: Bool, other: (String) -> Bool = { _ in false }) -> Int32 {
        guard !inChat else { return Reads.fail(inChatLine, code: 2) }
        guard store.revoke(name) || other(name) else { return Reads.fail("no grant named \(name)", code: 1) }
        print("revoked \(name)")
        return 0
    }

    /// `grants`: one line a service, after any others the machine prints. `approved`: the owner
    /// device that allowed it, nil when its approval doesn't check (the file is ignored); not
    /// given, nothing is said of it.
    package static func lines(_ store: ServiceGrantStore, approved: ((ServiceGrant) -> String?)? = nil) -> [String] {
        store.names().map { name in
            guard let grant = store.load(name) else { return "\(name)\tservice\tignored: not a pass Kore made" }
            var line = "\(grant.name)\tservice\t\(grant.toLine)" + (grant.from.map { "\tfrom \($0)" } ?? "")
            if let approved { line += approved(grant).map { "\tallowed on \($0)" } ?? "\tignored: not allowed by you" }
            return line
        }
    }
}
