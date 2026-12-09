import Foundation
import KoreTrust

@MainActor
package struct BoxForget {
    package var defaults: UserDefaults?
    package var directory: NodeDirectory
    package var hosts: URL
    private var support: URL { hosts.deletingLastPathComponent() }
    package var net: KoreNetSwitch?

    package init(defaults: UserDefaults?, directory: NodeDirectory, hosts: URL, net: KoreNetSwitch?) {
        self.defaults = defaults
        self.directory = directory
        self.hosts = hosts
        self.net = net
    }

    static let listedKey = "boxHosts"
    static let prefixes = ["boxGrant.", "boxKoreHost.", "boxRecents.", BoxList.keysKey, BoxLayoutSwitch.cutoverPrefix]

    func names(_ key: String) -> (names: Set<String>, entries: [NodeDirectory.Entry]) { Self.names(key, in: directory) }

    static func names(_ key: String, in directory: NodeDirectory) -> (names: Set<String>, entries: [NodeDirectory.Entry]) {
        var names: Set<String> = [key]
        if NodeDirectory.isNodeKey(key) { names.insert(key.lowercased()) }
        var entries: [String: NodeDirectory.Entry] = [:]
        let all = directory.all
        for _ in 0..<2 {
            for entry in all.values where names.contains(entry.id.raw) || entry.ssh.map(names.contains) == true {
                entries[entry.id.raw] = entry
                names.insert(entry.id.raw)
                if let ssh = entry.ssh { names.insert(ssh) }
            }
        }
        return (names, entries.values.sorted { $0.id.raw < $1.id.raw })
    }

    @discardableResult
    package func forget(_ key: String, listed: [String]) -> Set<String> {
        let (names, entries) = names(key)
        HostLog.note(key, "forgotten", names.sorted().joined(separator: " "))
        for name in names { HostConnection.forget(name) }
        (net?.upgrades ?? BoxUpgrades.shared).forget(names)
        net?.forgetBox(names)
        drop(names: names, entries: entries)
        defaults?.set(listed.filter { !names.contains($0) }, forKey: Self.listedKey)
        let owed = Set(defaults?.stringArray(forKey: BoxStops.owedKey) ?? []).intersection(names)
        let switchOwed = (defaults?.dictionary(forKey: BoxStops.switchKey) ?? [:]).filter { names.contains($0.key) }
        for name in names {
            for prefix in Self.prefixes { defaults?.removeObject(forKey: prefix + name) }
            if let defaults { BoxChatStores.move(defaults, from: name, to: nil) }
        }
        if !owed.isEmpty, let defaults {
            let kept = entries.isEmpty ? owed : Set(entries.map { BoxStops.deviceKey($0.device) })
            defaults.set(Set(defaults.stringArray(forKey: BoxStops.owedKey) ?? []).union(kept).sorted(), forKey: BoxStops.owedKey)
        }
        if let on = switchOwed.values.first, let defaults {
            var owing = defaults.dictionary(forKey: BoxStops.switchKey) ?? [:]
            for name in switchOwed.keys { owing[name] = nil }
            for key in entries.isEmpty ? Set(switchOwed.keys) : Set(entries.map { BoxStops.deviceKey($0.device) }) { owing[key] = on }
            defaults.set(owing, forKey: BoxStops.switchKey)
        }
        let files = FileManager.default
        if let defaults { HostSync.drop(boxes: names, root: hosts, defaults: defaults) }
        for name in names { try? files.removeItem(at: HostCache(alias: name, root: hosts).folder) }
        let ids = Set(entries.map(\.id))
        for journal in NodeMigration.journals(support) where names.contains(journal.from) || ids.contains(journal.to) {
            try? files.removeItem(at: NodeMigration.migrations(support).appendingPathComponent(HostCache.safe(journal.from) + ".json"))
        }
        return names
    }

    private func drop(names: Set<String>, entries: [NodeDirectory.Entry]) {
        let devices = Set(entries.map(\.device))
        var removed: [DeviceRecord] = []
        if !devices.isEmpty {
            _ = try? book.update { records in
                removed = records.filter { $0.kind == .box && devices.contains($0.id) }
                records.removeAll { $0.kind == .box && devices.contains($0.id) }
            }
        }
        if !entries.isEmpty { directory.update { for entry in entries { $0[entry.id.raw] = nil } } }
        directory.forgetNames(names)
        NetPauses.shared.drop(names)
        guard !removed.isEmpty else { return }
        for record in removed { HostLog.audit("forget", ["device": record.id.uuidString.lowercased(), "kind": "box"]) }
        net?.boxForgotten(issued: removed.contains { $0.issuedBy != nil })
    }

    private var book: DeviceBook {
        if let net, let env = net.env { return net.book(env) }
        return DeviceBook(url: support.appendingPathComponent("net/devices.json"))
    }

    @discardableResult
    package func dropOrphans(listed: [String]) -> [String] {
        let listedKeys = Set(listed)
        let orphans = directory.all.values.filter { entry in
            !listedKeys.contains(entry.id.raw) && !(entry.ssh.map(listedKeys.contains) ?? false)
        }
        var names: Set<String> = []
        for entry in orphans {
            names.insert(entry.id.raw)
            if let ssh = entry.ssh, !listedKeys.contains(ssh) { names.insert(ssh) }
        }
        drop(names: names, entries: orphans)
        var kept = listedKeys
        for entry in directory.all.values where kept.contains(entry.id.raw) || entry.ssh.map(kept.contains) == true {
            kept.insert(entry.id.raw)
            if let ssh = entry.ssh { kept.insert(ssh) }
        }
        var unpaired: Set<String> = []
        if let defaults {
            unpaired = Set(SyncPairs.all(defaults).map(\.alias).filter { !kept.contains($0) && !kept.contains($0.lowercased()) })
            HostSync.drop(boxes: unpaired, root: hosts, defaults: defaults)
        }
        let dropped = orphans.map(\.id.raw) + unpaired
        if !dropped.isEmpty { HostLog.note("korenet", "orphans dropped", Set(dropped).sorted().joined(separator: " ")) }
        return Array(Set(dropped)).sorted()
    }
}
