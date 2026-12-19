import Foundation
import KoreTrust
import LinkProtocol
import Synchronization

package final class NodeDirectory: Sendable {
    package struct Entry: Codable, Equatable, Sendable {
        package var device: UUID
        package var name: String
        package var ssh: String?
        package var nodeKey: String?
        package var identityKey: Data
        package var enrolled: Bool
        package var rekeyed: Bool
        package var on: Bool
        package var lastNodeKey: String?
        package var nodeKeys: [String] = []
        package static let maxNodeKeys = 3
        package var identityChanged = false
        var changedKey: Data?
        package var pushed: Pushed?
        package var pending: [PendingDevice]?
        package var os: String?
        package var tailnet: String?
        package var own: NetNodeWire.Own?
        package var macOS: Bool { os == "macos" }

        package init(
            device: UUID, name: String, ssh: String?, nodeKey: String?, identityKey: Data, enrolled: Bool = false, rekeyed: Bool = false, on: Bool? = nil
        ) {
            self.device = device
            self.name = name
            self.ssh = ssh
            self.nodeKey = nodeKey
            self.identityKey = identityKey
            self.enrolled = enrolled
            self.rekeyed = rekeyed
            self.on = on ?? (nodeKey != nil)
            lastNodeKey = nodeKey
            nodeKeys = nodeKey.map { [$0] } ?? []
        }

        package init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            device = try c.decode(UUID.self, forKey: .device)
            name = try c.decode(String.self, forKey: .name)
            ssh = try c.decodeIfPresent(String.self, forKey: .ssh)
            nodeKey = try c.decodeIfPresent(String.self, forKey: .nodeKey)
            identityKey = try c.decode(Data.self, forKey: .identityKey)
            enrolled = try c.decode(Bool.self, forKey: .enrolled)
            rekeyed = try c.decode(Bool.self, forKey: .rekeyed)
            on = try c.decodeIfPresent(Bool.self, forKey: .on) ?? (nodeKey != nil)
            lastNodeKey = try c.decodeIfPresent(String.self, forKey: .lastNodeKey) ?? nodeKey
            nodeKeys = try c.decodeIfPresent([String].self, forKey: .nodeKeys) ?? [nodeKey, lastNodeKey].compactMap { $0 }
            identityChanged = try c.decodeIfPresent(Bool.self, forKey: .identityChanged) ?? false
            changedKey = try c.decodeIfPresent(Data.self, forKey: .changedKey)
            pushed = try c.decodeIfPresent(Pushed.self, forKey: .pushed)
            pending = try c.decodeIfPresent([PendingDevice].self, forKey: .pending)
            os = try c.decodeIfPresent(String.self, forKey: .os)
            tailnet = try c.decodeIfPresent(String.self, forKey: .tailnet)
            own = try? c.decodeIfPresent(NetNodeWire.Own.self, forKey: .own)
        }

        package var id: NodeID { NodeID(device.uuidString.lowercased()) }
        package var listening: Bool { on && nodeKey != nil }
        package func isPeer(_ key: String) -> Bool { knownKeys.contains(key) }

        package var knownKeys: [String] {
            var out: [String] = []
            for key in [nodeKey].compactMap({ $0 }) + nodeKeys + [lastNodeKey].compactMap({ $0 }) where !out.contains(key) && key != "ssh" { out.append(key) }
            return out
        }

        package mutating func know(_ keys: [String]) {
            var next = nodeKeys
            for key in keys.reversed() where !key.isEmpty && key != "ssh" {
                next.removeAll { $0 == key }
                next.insert(key, at: 0)
            }
            nodeKeys = Array(next.prefix(Self.maxNodeKeys))
        }
    }

    package struct Heard: Equatable, Sendable {
        package var entry: Entry
        package var replaced: Entry?
        package var refused = false
    }

    package static func heard(_ node: NetNodeWire.Node, before: Entry?, own: Entry? = nil, ssh: String?) -> Heard {
        let fresh = Entry(device: node.device, name: node.name, ssh: ssh, nodeKey: nil, identityKey: node.identityKey, on: false)
        let other = before.flatMap { $0.device == node.device ? nil : $0 }
        guard let before = own ?? (other == nil ? before : nil) else {
            return Heard(entry: fresh.hearing(node), replaced: other)
        }
        if before.identityKey != node.identityKey {
            var entry = before
            entry.identityChanged = true
            entry.changedKey = node.identityKey
            entry.nodeKey = nil
            return Heard(entry: entry, refused: true)
        }
        return Heard(entry: before.hearing(node), replaced: other)
    }

    package struct Pushed: Codable, Equatable, Sendable {
        package var by: UUID
        package var bookRev: Int
        package var boxRev: Int
        package var vouch: Bool?

        package init(by: UUID, bookRev: Int, boxRev: Int, vouch: Bool? = nil) {
            self.by = by
            self.bookRev = bookRev
            self.boxRev = boxRev
            self.vouch = vouch
        }
    }

    package static let defaultsKey = "koreNodes"
    private static let current = Mutex<NodeDirectory?>(nil)

    package static var shared: NodeDirectory {
        get {
            current.withLock { held in
                if let held { return held }
                let made = NodeDirectory(defaults: .standard)
                held = made
                return made
            }
        }
        set { current.withLock { $0 = newValue } }
    }

    private nonisolated(unsafe) let defaults: UserDefaults
    private let cache = Mutex<[String: Entry]?>(nil)

    package init(defaults: UserDefaults) { self.defaults = defaults }

    package var all: [String: Entry] {
        cache.withLock { cached in
            if let cached { return cached }
            let read = defaults.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
            cached = read
            return read
        }
    }

    package func update(_ change: (inout [String: Entry]) -> Void) {
        cache.withLock { cached in
            var entries = cached ?? (defaults.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:])
            change(&entries)
            cached = entries
            defaults.set(try? JSONEncoder().encode(entries), forKey: Self.defaultsKey)
        }
    }

    package func upsert(_ entry: Entry) { update { $0[entry.id.raw] = entry } }

    package func entry(forKey key: String) -> Entry? {
        let entries = all
        if let byId = entries[key.lowercased()] { return byId }
        return entries.values.first { $0.ssh == key && !$0.rekeyed }
    }

    static func isNodeKey(_ key: String) -> Bool { UUID(uuidString: key) != nil }

    package func sshAlias(forKey key: String) -> String? {
        guard Self.isNodeKey(key) else { return key }
        return all[key.lowercased()]?.ssh
    }

    package func name(forKey key: String) -> String {
        if let renamed = renamed(key) { return renamed }
        let entries = all
        if let entry = entries[key.lowercased()] ?? entries.values.first(where: { $0.ssh == key }), !entry.name.isEmpty { return entry.name }
        guard !Self.isNodeKey(key) else { return key }
        return found(key) ?? key
    }

    package static func sshRoute(_ alias: String) -> String { "SSH (\(alias))" }

    static let foundKey = "koreNodeHostnames"
    private let foundNames = Mutex<[String: String]?>(nil)

    package func found(_ alias: String) -> String? {
        foundNames.withLock { held in
            if let held { return held[alias] }
            let read = defaults.dictionary(forKey: Self.foundKey) as? [String: String] ?? [:]
            held = read
            return read[alias]
        }
    }

    package func noteFound(_ hostname: String?, alias: String) {
        guard let name = hostname.flatMap(Self.deviceName) else { return }
        foundNames.withLock { held in
            var given = held ?? (defaults.dictionary(forKey: Self.foundKey) as? [String: String] ?? [:])
            guard given[alias] != name else { return }
            given[alias] = name
            held = given
            defaults.set(given, forKey: Self.foundKey)
        }
    }

    package static func deviceName(_ hostname: String) -> String? {
        let first = hostname.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".").first.map(String.init) ?? ""
        let kept = String(first.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_-".unicodeScalars.contains($0)) }.prefix(64))
        return kept.isEmpty || kept == "localhost" ? nil : kept
    }

    static let namesKey = "koreNodeNames"
    private let names = Mutex<[String: String]?>(nil)

    private func renamed(_ key: String) -> String? {
        let given = names.withLock { held in
            if let held { return held }
            let read = storedNames()
            held = read
            return read
        }
        guard !given.isEmpty else { return nil }
        if let name = given[key] { return name }
        let entries = all
        let entry = entries[key.lowercased()] ?? entries.values.first { $0.ssh == key }
        return entry.flatMap { given[$0.id.raw] ?? $0.ssh.flatMap { given[$0] } }
    }

    static let aliasNamesGoneKey = "koreNodeNamesAliasFree"

    private func storedNames() -> [String: String] {
        let read = defaults.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:]
        guard !defaults.bool(forKey: Self.aliasNamesGoneKey) else { return read }
        let kept = Self.withoutAliasNames(read, entries: all)
        if kept.count != read.count { defaults.set(kept, forKey: Self.namesKey) }
        defaults.set(true, forKey: Self.aliasNamesGoneKey)
        return kept
    }

    static func withoutAliasNames(_ given: [String: String], entries: [String: Entry]) -> [String: String] {
        given.filter { key, name in
            if name == key, !isNodeKey(key) { return false }
            let entry = entries[key.lowercased()] ?? entries.values.first { $0.ssh == key }
            return entry?.ssh != name
        }
    }

    package func rename(_ key: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        names.withLock { held in
            var given = held ?? storedNames()
            var keys: Set<String> = [key]
            if let entry = all[key.lowercased()] ?? all.values.first(where: { $0.ssh == key }) {
                keys.insert(entry.id.raw)
                if let ssh = entry.ssh { keys.insert(ssh) }
            }
            for k in keys { given[k] = nil }
            if !trimmed.isEmpty { given[key] = String(trimmed.prefix(64)) }
            held = given
            defaults.set(given, forKey: Self.namesKey)
        }
    }

    package func forgetNames(_ keys: Set<String>) {
        names.withLock { held in
            let given = held ?? storedNames()
            let kept = given.filter { !keys.contains($0.key) }
            held = kept
            if kept.count != given.count { defaults.set(kept, forKey: Self.namesKey) }
        }
        foundNames.withLock { held in
            let found = held ?? (defaults.dictionary(forKey: Self.foundKey) as? [String: String] ?? [:])
            let kept = found.filter { !keys.contains($0.key) }
            held = kept
            if kept.count != found.count { defaults.set(kept, forKey: Self.foundKey) }
        }
    }

    @discardableResult
    package func forgetSSH(_ key: String) -> String? {
        guard let entry = entry(forKey: key) ?? all.values.first(where: { $0.ssh == key }), entry.rekeyed, let alias = entry.ssh else { return nil }
        update { $0[entry.id.raw]?.ssh = nil }
        return alias
    }

    package func keepPending(_ list: [PendingDevice], forKey key: String) {
        guard let entry = entry(forKey: key), (entry.pending ?? []) != list else { return }
        update { $0[entry.id.raw]?.pending = list.isEmpty ? nil : list }
    }

    package func know(_ key: String, device: UUID) {
        let id = device.uuidString.lowercased()
        guard let entry = all[id], entry.nodeKeys.first != key else { return }
        update { $0[id]?.know([key]) }
    }

    package func notePushed(_ pushed: Pushed?, device: UUID) {
        let key = device.uuidString.lowercased()
        guard let entry = all[key], entry.pushed != pushed else { return }
        update { $0[key]?.pushed = pushed }
    }

    package func forget(_ key: String) {
        guard let entry = entry(forKey: key) else { return }
        update { $0[entry.id.raw] = nil }
    }
}

extension NodeDirectory.Entry {
    func hearing(_ node: NetNodeWire.Node) -> Self {
        var entry = self
        entry.name = node.name
        entry.identityChanged = false
        entry.changedKey = nil
        entry.on = node.on
        entry.nodeKey = node.on ? node.nodeKey : nil
        if let key = entry.nodeKey { entry.lastNodeKey = key }
        entry.know((node.nodeKeys ?? []) + [entry.nodeKey].compactMap { $0 })
        if let os = node.os { entry.os = os }
        if let tailnet = node.tailnet { entry.tailnet = tailnet }
        entry.own = node.own
        return entry
    }
}
