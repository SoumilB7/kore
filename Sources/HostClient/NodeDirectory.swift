import Foundation
import KoreTrust
import LinkProtocol
import Synchronization

/// The boxes this Mac knows on KoreNet (phase 18 step 5a), in Kore's settings (`koreNodes`):
/// each box's device id, the name and SSH alias it's shown and reached by, its tailnet node key
/// as it last said, and whether this Mac enrolled there. A box's stores are keyed by its alias
/// until its first KoreNet welcome rekeys them to its `NodeID` (the device id); from then on its
/// key here resolves to the alias for SSH (`BoxAddress`) and to the name for words.
/// Memory reads only: UserDefaults keeps its domain in memory.
package final class NodeDirectory: Sendable {
    package struct Entry: Codable, Equatable, Sendable {
        package var device: UUID
        package var name: String
        /// The SSH alias it was set up by, for the SSH route.
        package var ssh: String?
        package var nodeKey: String?
        package var identityKey: Data
        /// This Mac enrolled there (`attach --proto 2`).
        package var enrolled: Bool
        /// Its stores moved to its id (`NodeMigration`).
        package var rekeyed: Bool
        /// The box is on KoreNet (`kore-host net on`), listening or not.
        package var on: Bool
        /// The node key it last listened on, kept while its Tailscale is off.
        package var lastNodeKey: String?
        /// Every node key this box has been on or said it has (installed Tailscale's, Kore's own),
        /// newest first, at most `maxNodeKeys`: the dialer tries each online one.
        package var nodeKeys: [String] = []
        package static let maxNodeKeys = 3
        /// It said another identity key under the same id: refused until it's forgotten.
        package var identityChanged = false
        /// The other identity key it said (0.3.12): Devices shows both prints, to check on the box.
        package var changedKey: Data?
        /// What this Mac last pushed there and the box took (`devices.set{merge}`): a box link that
        /// comes up is caught up only when something changed since.
        package var pushed: Pushed?
        /// The devices waiting there for an Allow, as the box last said (`devices.pending`): the
        /// Waiting list with no window open.
        package var pending: [PendingDevice]?
        /// The box's system as it last said (`linux`, `macos`; nil before it did).
        package var os: String?
        /// Its tailnet as it last said: `tailscale` or `kore` (Kore's own).
        package var tailnet: String?
        /// Kore's own tailnet there as it last said: signed in as whom, or signed out and why.
        package var own: NetNodeWire.Own?
        /// A Mac box: its owner opens Tailscale there, never a Linux line.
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
            // Kept before these were: a node key meant on and listening.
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
        /// On KoreNet and reachable there now: its node key is the one it listens on.
        package var listening: Bool { on && nodeKey != nil }
        /// A tailnet peer with `key` is this box: its node key now, or the last one while its
        /// Tailscale is off (the peer coming online is the box coming back).
        package func isPeer(_ key: String) -> Bool { knownKeys.contains(key) }

        /// Its node keys to dial, best first: the one it listens on now, then every other known.
        package var knownKeys: [String] {
            var out: [String] = []
            for key in [nodeKey].compactMap({ $0 }) + nodeKeys + [lastNodeKey].compactMap({ $0 }) where !out.contains(key) && key != "ssh" { out.append(key) }
            return out
        }

        /// A node key heard for it (said, or proven by a dial): first, the oldest past the cap goes.
        package mutating func know(_ keys: [String]) {
            var next = nodeKeys
            for key in keys.reversed() where !key.isEmpty && key != "ssh" {
                next.removeAll { $0 == key }
                next.insert(key, at: 0)
            }
            nodeKeys = Array(next.prefix(Self.maxNodeKeys))
        }
    }

    /// What a box's `net.node` changes here (`KoreNetSwitch.said`).
    package struct Heard: Equatable, Sendable {
        /// The entry to keep.
        package var entry: Entry
        /// Another device behind the same alias (a wiped box): its entry goes, the new one replaces it.
        package var replaced: Entry?
        /// Same id, another identity key: nothing else is taken from it.
        package var refused = false
    }

    /// A box's `net.node`, said over the link `ssh` reaches it by, against the entry its key had
    /// (`before`) and the one its device id has (`own`). The same device id is the same box under
    /// any key (its alias, a rekeyed id): never another device, nothing of it replaced.
    package static func heard(_ node: NetNodeWire.Node, before: Entry?, own: Entry? = nil, ssh: String?) -> Heard {
        let fresh = Entry(device: node.device, name: node.name, ssh: ssh, nodeKey: nil, identityKey: node.identityKey, on: false)
        // Another box behind the same alias goes; the device that said this stays as it was kept.
        let other = before.flatMap { $0.device == node.device ? nil : $0 }
        guard let before = own ?? (other == nil ? before : nil) else {
            // A new entry, never the old one's trust.
            return Heard(entry: fresh.hearing(node), replaced: other)
        }
        if before.identityKey != node.identityKey {
            // Refused: never dialled on the tailnet as it was (its last key kept for the record),
            // so it stays on SSH quietly until it's forgotten.
            var entry = before
            entry.identityChanged = true
            entry.changedKey = node.identityKey
            entry.nodeKey = nil
            return Heard(entry: entry, refused: true)
        }
        return Heard(entry: before.hearing(node), replaced: other)
    }

    /// A push the box took: which Mac identity sent it, the Mac book's rev it carried, and the
    /// box book's rev after it.
    package struct Pushed: Codable, Equatable, Sendable {
        package var by: UUID
        package var bookRev: Int
        package var boxRev: Int
        /// The box took it as a `devices.vouch` box (0.3.12): its `removed` too, a Mac's among them.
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

    /// Kore's: over the standard defaults unless set (tests set their own).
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

    /// Every entry, by device id (lowercased).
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

    /// The entry a store key names: a device id, or the alias of a box not rekeyed yet.
    package func entry(forKey key: String) -> Entry? {
        let entries = all
        if let byId = entries[key.lowercased()] { return byId }
        return entries.values.first { $0.ssh == key && !$0.rekeyed }
    }

    /// Whether a store key is a KoreNet node's id (a device id), not an alias.
    package static func isNodeKey(_ key: String) -> Bool { UUID(uuidString: key) != nil }

    /// The SSH alias behind a store key: the alias itself, or a rekeyed box's.
    package func sshAlias(forKey key: String) -> String? {
        guard Self.isNodeKey(key) else { return key }
        return all[key.lowercased()]?.ssh
    }

    /// What a box is called in words: the name the owner gave it, else its own device name (the
    /// name it says on KoreNet, else the host name its setup found), never the SSH alias it was
    /// set up by while it has one (the alias is a route: "SSH (mybox-cf)"). A key nothing is
    /// known of is its own name.
    package func name(forKey key: String) -> String {
        if let renamed = renamed(key) { return renamed }
        let entries = all
        if let entry = entries[key.lowercased()] ?? entries.values.first(where: { $0.ssh == key }), !entry.name.isEmpty { return entry.name }
        guard !Self.isNodeKey(key) else { return key }
        return found(key) ?? key
    }

    /// The route words for a box key's SSH alias, when it has one: "SSH (mybox-cf)".
    package static func sshRoute(_ alias: String) -> String { "SSH (\(alias))" }

    // MARK: Host names found by setup

    package static let foundKey = "koreNodeHostnames"
    private let foundNames = Mutex<[String: String]?>(nil)

    /// The host name a box's setup found (`BoxMachine.hostname`), by the alias it was found over.
    package func found(_ alias: String) -> String? {
        foundNames.withLock { held in
            if let held { return held[alias] }
            let read = defaults.dictionary(forKey: Self.foundKey) as? [String: String] ?? [:]
            held = read
            return read[alias]
        }
    }

    /// Keeps the host name found over `alias` (a short, printable name only).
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

    /// A host name as a device's name: its first label, printable, at most 64 characters; nil
    /// when nothing is left ("localhost" says nothing either).
    package static func deviceName(_ hostname: String) -> String? {
        let first = hostname.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".").first.map(String.init) ?? ""
        let kept = String(first.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_-".unicodeScalars.contains($0)) }.prefix(64))
        return kept.isEmpty || kept == "localhost" ? nil : kept
    }

    // MARK: Names given in Devices

    package static let namesKey = "koreNodeNames"
    private let names = Mutex<[String: String]?>(nil)

    /// The name the owner gave a box in Devices (Rename), by any key it goes by.
    private func renamed(_ key: String) -> String? {
        let given = names.withLock { held in
            if let held { return held }
            let read = Self.withoutAliasNames(defaults.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:], entries: all)
            if read.count != (defaults.dictionary(forKey: Self.namesKey)?.count ?? 0) { defaults.set(read, forKey: Self.namesKey) }
            held = read
            return read
        }
        guard !given.isEmpty else { return nil }
        if let name = given[key] { return name }
        let entries = all
        let entry = entries[key.lowercased()] ?? entries.values.first { $0.ssh == key }
        return entry.flatMap { given[$0.id.raw] ?? $0.ssh.flatMap { given[$0] } }
    }

    /// Names kept before a box was called by its own name (0.3.9 and before showed the alias): a
    /// "given" name that's only the box's SSH alias goes, so the box's real name shows. Read once.
    static func withoutAliasNames(_ given: [String: String], entries: [String: Entry]) -> [String: String] {
        given.filter { key, name in
            if name == key, !isNodeKey(key) { return false }
            let entry = entries[key.lowercased()] ?? entries.values.first { $0.ssh == key }
            return entry?.ssh != name
        }
    }

    /// Renames a box in words (Devices ⋯ Rename); an empty name goes back to its own.
    package func rename(_ key: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        names.withLock { held in
            var given = held ?? (defaults.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:])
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

    /// A forgotten box's given names, by every key it went by.
    package func forgetNames(_ keys: Set<String>) {
        names.withLock { held in
            let given = held ?? (defaults.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:])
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

    /// Forgets the SSH route a box was set up by (Devices ⋯ Forget this SSH route): KoreNet
    /// carries it from now on; the alias stays in the SSH config, and adding it again is a first add.
    /// Only for a box whose stores moved to its id (nothing is keyed by the alias any more).
    @discardableResult
    package func forgetSSH(_ key: String) -> String? {
        guard let entry = entry(forKey: key) ?? all.values.first(where: { $0.ssh == key }), entry.rekeyed, let alias = entry.ssh else { return nil }
        update { $0[entry.id.raw]?.ssh = nil }
        return alias
    }

    /// Keeps the box's pending list on its entry (a box without one keeps nothing).
    package func keepPending(_ list: [PendingDevice], forKey key: String) {
        guard let entry = entry(forKey: key), (entry.pending ?? []) != list else { return }
        update { $0[entry.id.raw]?.pending = list.isEmpty ? nil : list }
    }

    /// A node key the box was reached on (its proof held): kept with its others.
    package func know(_ key: String, device: UUID) {
        let id = device.uuidString.lowercased()
        guard let entry = all[id], entry.nodeKeys.first != key else { return }
        update { $0[id]?.know([key]) }
    }

    /// Notes what the box took of this Mac's push.
    package func notePushed(_ pushed: Pushed?, device: UUID) {
        let key = device.uuidString.lowercased()
        guard let entry = all[key], entry.pushed != pushed else { return }
        update { $0[key]?.pushed = pushed }
    }

    /// Forgets a box's KoreNet entry (Devices ⋯ Remove).
    package func forget(_ key: String) {
        guard let entry = entry(forKey: key) else { return }
        update { $0[entry.id.raw] = nil }
    }
}

extension NodeDirectory.Entry {
    /// What the box said of its KoreNet: on or off, and the node key it listens on now (the last
    /// one kept while its Tailscale is off).
    func hearing(_ node: NetNodeWire.Node) -> Self {
        var entry = self
        entry.name = node.name
        entry.identityChanged = false
        entry.changedKey = nil
        entry.on = node.on
        entry.nodeKey = node.on ? node.nodeKey : nil
        if let key = entry.nodeKey { entry.lastNodeKey = key }
        // Every node it has (Kore's own signed in beside Tailscale too): known before it moves.
        entry.know((node.nodeKeys ?? []) + [entry.nodeKey].compactMap { $0 })
        if let os = node.os { entry.os = os }
        if let tailnet = node.tailnet { entry.tailnet = tailnet }
        entry.own = node.own
        return entry
    }
}
