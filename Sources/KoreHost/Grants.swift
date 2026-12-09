import Foundation
import KoreTrust
import LinkProtocol

package enum GrantControl: String, Codable, Sendable, CaseIterable, Comparable {
    case watch, act, full

    package init?(_ abilities: Ability) {
        let held = abilities.effective
        if held.contains(.run) {
            self = .full
        } else if held.contains(.ask) {
            self = .act
        } else if held.contains(.read) {
            self = .watch
        } else {
            return nil
        }
    }

    package var abilities: Ability {
        switch self {
        case .full: [.read, .ask, .run]
        case .act: [.read, .ask]
        case .watch: [.read]
        }
    }

    package static func < (a: GrantControl, b: GrantControl) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

package struct Grant: Codable, Sendable, Equatable {
    package var v = 1
    package var name: String
    package var socket: String
    package var secret: String
    package var control: GrantControl
    package var created: Int
    package var device: UUID?
    package var expires: Int?

    package init(name: String, socket: String, secret: String, control: GrantControl, created: Int, device: UUID? = nil, expires: Int? = nil) {
        self.name = name
        self.socket = socket
        self.secret = secret
        self.control = control
        self.created = created
        self.device = device
        self.expires = expires
    }

    package func expired(at now: Date) -> Bool { expires.map { Double($0) <= now.timeIntervalSince1970 } ?? false }

    static let upgradeGrace: TimeInterval = 30 * 86400

    package static func valid(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && !name.hasPrefix(".")
            && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || "._-".unicodeScalars.contains($0) }
    }
}

package struct GrantStore: Sendable {
    package let folder: URL

    package init(_ folder: URL) { self.folder = folder }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name + ".json") }

    package func load(_ name: String) -> Grant? {
        guard Grant.valid(name), let data = try? Data(contentsOf: file(name)) else { return nil }
        return try? JSONDecoder().decode(Grant.self, from: data)
    }

    package func current(_ name: String, secret: String, at time: Date = Date()) -> Grant? {
        guard let now = load(name), now.secret == secret, !now.expired(at: time) else { return nil }
        return now
    }

    package func save(_ grant: Grant) throws {
        guard Grant.valid(grant.name) else { throw GrantError.badName }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try HostPaths.privateFile(encoder.encode(grant), to: file(grant.name))
    }

    package func names() -> Set<String>? {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        return Set(files.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) })
    }

    package func all() -> [Grant] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted().compactMap(load)
    }

    @discardableResult
    package func allow(_ name: String, control: GrantControl, socket: URL, known: (UUID) -> Bool = { _ in true }, now: Date = Date()) throws -> Grant {
        guard Grant.valid(name) else { throw GrantError.badName }
        let bound = load(name).flatMap { old in old.device.map { (device: $0, expires: old.expires) } }.flatMap { known($0.device) ? $0 : nil }
        let expires = bound?.expires.map { Double($0) <= now.timeIntervalSince1970 ? Int(now.timeIntervalSince1970 + Grant.upgradeGrace) : $0 }
        let grant = Grant(
            name: name, socket: socket.path, secret: LinkProof.random(32), control: control,
            created: Int(now.timeIntervalSince1970), device: bound?.device, expires: expires)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try HostPaths.privateFile(encoder.encode(grant), to: file(name))
        return grant
    }

    @discardableResult
    package func revoke(_ name: String) -> Bool {
        guard Grant.valid(name) else { return false }
        return (try? FileManager.default.removeItem(at: file(name))) != nil
    }
}

package enum GrantError: Error, CustomStringConvertible {
    case badName
    package var description: String { "A grant's name is letters, digits and ._- (up to 64)." }
}

package enum HostRekeys {
    package struct Rekey: Codable, Equatable, Sendable {
        package var name: String
        package var grant: String
        package var at: Int
        package var how: String?
        package var device: UUID?
    }

    package struct Asked: Codable, Equatable, Sendable {
        package var device: UUID
        package var name: String
        package var oldKey: Data
        package var newKey: Data
        package var at: Int
    }

    static func file(_ paths: HostPaths) -> URL { paths.state.appendingPathComponent("rekeys.json") }
    static func askedFile(_ paths: HostPaths) -> URL { paths.state.appendingPathComponent("rekey-asks.json") }

    package static func note(_ name: String, grant: String, at now: Date, paths: HostPaths, how: String? = nil, device: UUID? = nil) {
        var all = read(paths)
        all.append(Rekey(name: name, grant: grant, at: Int(now.timeIntervalSince1970), how: how, device: device))
        guard let data = try? JSONEncoder().encode(Array(all.suffix(20))) else { return }
        try? HostPaths.privateFile(data, to: file(paths))
    }

    package static func read(_ paths: HostPaths) -> [Rekey] {
        (try? Data(contentsOf: file(paths))).flatMap { try? JSONDecoder().decode([Rekey].self, from: $0) } ?? []
    }

    package static func lines(_ paths: HostPaths, now: Date = Date(), within: TimeInterval = 86400) -> [String] {
        let time = DateFormatter()
        time.dateFormat = "HH:mm"
        time.timeZone = TimeZone(identifier: "UTC")
        return read(paths).filter { now.timeIntervalSince1970 - Double($0.at) <= within }.reversed().map {
            let at = time.string(from: Date(timeIntervalSince1970: Double($0.at)))
            return $0.how == nil
                ? "\($0.name)'s key was replaced over SSH at \(at) UTC"
                : "\($0.name)'s key changed at \(at) UTC. If this wasn't you, remove it."
        }
    }

    static func told(_ change: Rekey) -> String { "\(change.device?.uuidString ?? change.name)@\(change.at)" }

    package static func asked(_ paths: HostPaths) -> [Asked] {
        (try? Data(contentsOf: askedFile(paths))).flatMap { try? JSONDecoder().decode([Asked].self, from: $0) } ?? []
    }

    package static func ask(_ asked: Asked, paths: HostPaths) {
        var all = Self.asked(paths).filter { $0.device != asked.device }
        all.append(asked)
        guard let data = try? JSONEncoder().encode(Array(all.suffix(10))) else { return }
        try? HostPaths.privateFile(data, to: askedFile(paths))
    }

    package static func dropAsk(_ device: UUID, paths: HostPaths) {
        let all = asked(paths).filter { $0.device != device }
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? HostPaths.privateFile(data, to: askedFile(paths))
    }
}
