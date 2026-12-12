import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

package struct ServiceGrant: Codable, Sendable, Equatable {
    package var v = 2
    package var name: String
    package var secret: String
    package var to: String?
    package var toTitle: String?
    package var from: String?
    package var machine: String
    package var passHash: String
    package var created: Int
    package var by: String
    package var signature: String

    package init(
        name: String, secret: String, to: String?, toTitle: String? = nil, from: String? = nil, machine: String, passHash: String, created: Int, by: String,
        signature: String
    ) {
        (self.name, self.secret, self.to, self.toTitle, self.from) = (name, secret, to, toTitle, from)
        (self.machine, self.passHash, self.created, self.by, self.signature) = (machine, passHash, created, by, signature)
    }

    package func reaches(_ ids: [String?]) -> Bool {
        guard let to = to?.lowercased() else { return true }
        return ids.contains { $0?.lowercased() == to }
    }

    package var toLine: String {
        guard let to else { return "any chat" }
        return toTitle.map { "\u{201C}\($0)\u{201D} (\(ShortID.of(to)))" } ?? "chat \(ShortID.of(to))"
    }

    package static func validName(_ name: String) -> Bool {
        (1...64).contains(name.count) && !name.hasPrefix(".")
            && name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    package static func validTo(_ ref: String) -> Bool {
        (8...36).contains(ref.count) && ref.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdefABCDEF-").contains($0) }
    }

    package static func validFrom(_ from: String) -> Bool {
        guard (2...1024).contains(from.utf8.count), !from.contains("\n"), !from.contains("\0") else { return false }
        if from.hasPrefix("/") { return !from.hasSuffix("/") }
        return isUnit(from)
    }

    static func isUnit(_ from: String) -> Bool {
        (from.hasSuffix(".service") || from.hasSuffix(".scope")) && from.count <= 256
            && from.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ":_.@-\\".unicodeScalars.contains($0)) }
    }

    package static func same(_ a: String, _ b: String) -> Bool {
        let (x, y) = (Array(a.utf8), Array(b.utf8))
        guard x.count == y.count, !x.isEmpty else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

package struct ServiceRequest: Codable, Sendable, Equatable {
    package var name: String
    package var to: String?
    package var from: String?

    package init(name: String, to: String?, from: String?) {
        (self.name, self.to, self.from) = (name, to, from)
    }
}

// Re-read grants on every send, never cache: a revoke must take effect at the next send.
package struct ServiceGrantStore: Sendable {
    package let folder: URL

    package init(folder: URL) { self.folder = folder }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name + ".json") }

    package func load(_ name: String) -> ServiceGrant? {
        guard ServiceGrant.validName(name), let data = try? Data(contentsOf: file(name)) else { return nil }
        return try? JSONDecoder().decode(ServiceGrant.self, from: data)
    }

    package func current(_ name: String, secret: String) -> ServiceGrant? {
        guard let now = load(name), ServiceGrant.same(now.secret, secret) else { return nil }
        return now
    }

    package func all() -> [ServiceGrant] { names().compactMap(load) }

    package func names() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.map { String($0.dropLast(5)) }.sorted()
    }

    package var count: Int { names().count }

    package func save(_ grant: ServiceGrant) throws {
        guard ServiceGrant.validName(grant.name) else { throw ServiceGrantError.badName }
        if let old = load(grant.name), old.passHash != grant.passHash { try tombstone(old) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try store(encoder.encode(grant), to: file(grant.name))
    }

    @discardableResult
    package func revoke(_ name: String) -> Bool {
        guard ServiceGrant.validName(name) else { return false }
        if let grant = load(name) { try? tombstone(grant) }
        return (try? FileManager.default.removeItem(at: file(name))) != nil
    }

    package func revoked() -> Set<String> {
        guard let data = try? Data(contentsOf: revokedFile), let hashes = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(hashes)
    }

    static let revokedMost = 1024
    private var revokedFile: URL { folder.appendingPathComponent(".revoked") }
    private var floorsFile: URL { folder.appendingPathComponent(".floors") }

    package func isRevoked(_ grant: ServiceGrant) -> Bool {
        if revoked().contains(grant.passHash) { return true }
        guard let floor = floors()[grant.name] else { return false }
        return grant.created < floor
    }

    func floors() -> [String: Int] {
        guard let data = try? Data(contentsOf: floorsFile) else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    static let floorsMost = 4096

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

    package static func secret() -> String {
        var random = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &random)) }.joined()
    }

    // Create the file 0600 from its first byte and rename into place, so a pass is never readable by others.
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

package enum ServiceCommands {
    package static func usage(_ tool: String) -> String {
        """
        \(tool) allow <name> --service [--to <chat id>] [--from <program>]
                                     a service: a program that sends messages into chats, once you Allow it
        \(tool) revoke <name>                             ends a service (or a grant)
        \(tool) grants                                    lists them
        """
    }

    package static let inChatLine = "A service is yours to make: run this in your own terminal, not in a chat."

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

    package static func revoke(_ name: String, _ store: ServiceGrantStore, inChat: Bool, other: (String) -> Bool = { _ in false }) -> Int32 {
        guard !inChat else { return Reads.fail(inChatLine, code: 2) }
        guard store.revoke(name) || other(name) else { return Reads.fail("no grant named \(name)", code: 1) }
        print("revoked \(name)")
        return 0
    }

    package static func lines(_ store: ServiceGrantStore, approved: ((ServiceGrant) -> String?)? = nil) -> [String] {
        store.names().map { name in
            guard let grant = store.load(name) else { return "\(name)\tservice\tignored: not a pass Kore made" }
            var line = "\(grant.name)\tservice\t\(grant.toLine)" + (grant.from.map { "\tfrom \($0)" } ?? "")
            if let approved { line += approved(grant).map { "\tallowed on \($0)" } ?? "\tignored: not allowed by you" }
            return line
        }
    }
}
