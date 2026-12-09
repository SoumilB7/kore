import Foundation
import HostClient
import KoreCore
import KoreNet
import KoreTrust
import LinkProtocol
import Synchronization
import Tailnet
import Testing
import src

@MainActor
@Suite("korenet box pin", .serialized, .timeLimit(.minutes(1)))
struct NetRepinTests {
    static func phone() -> DeviceRecord {
        DeviceRecord(id: UUID(), name: "Pixel 9", kind: .phone, abilities: [.read, .ask], identityKey: Data([2]), nodeKeys: ["nodekey:p9"], userId: 7, fqdn: "", added: Date())
    }

    @Test func aLaunchUnderOtherSettingsLeavesTheOwnersPins() throws {
        let support = netScratch().appendingPathComponent("Kore", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support.deletingLastPathComponent()) }
        let hosts = support.appendingPathComponent("hosts", isDirectory: true)
        let owner = suite()
        let ownerDirectory = NodeDirectory(defaults: owner)
        let device = UUID()
        let entry = NodeDirectory.Entry(
            device: device, name: "mybox", ssh: "mybox", nodeKey: "nodekey:box", identityKey: Data([1]), enrolled: true, rekeyed: true, on: true)
        ownerDirectory.upsert(entry)
        owner.set([entry.id.raw], forKey: "boxHosts")
        let book = DeviceBook(url: support.appendingPathComponent("net/devices.json"))
        let pin = DeviceRecord(
            id: device, name: "mybox", kind: .box, abilities: [.read, .ask, .run], identityKey: Data([1]), nodeKeys: ["nodekey:box"], userId: 7, fqdn: "",
            added: Date())
        let phone = Self.phone()
        try book.update { $0 = [phone, pin] }
        let rev = try book.read().rev

        let other = BoxForget(defaults: suite(), directory: NodeDirectory(defaults: suite()), hosts: hosts, net: nil)
        #expect(other.dropOrphans(listed: []).isEmpty)
        #expect(try book.read().devices.map(\.id) == [phone.id, device] && book.read().rev == rev)

        let own = BoxForget(defaults: owner, directory: ownerDirectory, hosts: hosts, net: nil)
        #expect(own.dropOrphans(listed: [entry.id.raw]).isEmpty)
        #expect(try book.read().devices.map(\.id) == [phone.id, device] && ownerDirectory.all[entry.id.raw]?.enrolled == true)
    }

    @Test func theSameDeviceUnderAnotherKeyIsNeverReplaced() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let directory = NodeDirectory(defaults: defaults)
        let local = FakeTailnet()
        let (switcher, settled) = netSwitch(defaults, root: root, directory: directory) {
            fakeEnv(.state(.running), local: local, root: root, defaults: defaults, calls: EnvCalls())
        }
        switcher.set(true)
        #expect(await arrives(settled) { $0 == "chose" })
        let book = switcher.book(try #require(switcher.env))
        let mybox = FakeNetBox(root: root)
        var entry = NodeDirectory.Entry(
            device: mybox.device, name: "box-1", ssh: "mybox", nodeKey: mybox.nodeKey, identityKey: mybox.identity.publicKey, enrolled: true, rekeyed: true,
            on: true)
        entry.pushed = .init(by: UUID(), bookRev: 3, boxRev: 2)
        directory.upsert(entry)
        var pin = mybox.pinned
        pin.nodeKeys = [mybox.nodeKey]
        pin.userId = 7
        try book.update { $0 = [pin] }
        let cache = root.appendingPathComponent("hosts")

        let byAlias = HostConnection(alias: "mybox", cache: HostCache(alias: "mybox", root: cache)) { FakeHost.pair().0 }
        switcher.said(mybox.node, on: byAlias)
        #expect(directory.all.count == 1 && directory.all[entry.id.raw] == entry)
        #expect(try book.read().devices.map(\.id) == [mybox.device])

        let stale = FakeNetBox(root: root)
        let staleEntry = NodeDirectory.Entry(device: stale.device, name: "box-1", ssh: "mybox", nodeKey: nil, identityKey: stale.identity.publicKey)
        directory.upsert(staleEntry)
        try book.update { $0.append(stale.pinned) }
        let again = HostConnection(alias: "mybox", cache: HostCache(alias: "mybox", root: cache)) { FakeHost.pair().0 }
        switcher.said(mybox.node, on: again)
        #expect(directory.all.keys.sorted() == [entry.id.raw] && directory.all[entry.id.raw] == entry)
        #expect(try book.read().devices.map(\.id) == [mybox.device])

        let wiped = FakeNetBox(root: root)
        let other = HostConnection(alias: "otherbox", cache: HostCache(alias: "otherbox", root: cache)) { FakeHost.pair().0 }
        let otherBox = FakeNetBox(root: root)
        directory.upsert(.init(device: otherBox.device, name: "box-1", ssh: "otherbox", nodeKey: nil, identityKey: otherBox.identity.publicKey, enrolled: true))
        try book.update { $0.append(otherBox.pinned) }
        switcher.said(wiped.node, on: other)
        let fresh = try #require(directory.all[wiped.device.uuidString.lowercased()])
        #expect(!fresh.enrolled && fresh.ssh == "otherbox" && directory.all[otherBox.device.uuidString.lowercased()] == nil)
        #expect(try book.read().devices.map(\.id) == [mybox.device])
        switcher.set(false)
    }

    @Test func anEnrolledBoxWhosePinIsGoneReenrollsAndComesBackOnTheTailnet() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let secrets = MemorySecrets()
        let identity = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
        let directory = NodeDirectory(defaults: defaults)
        let box = FakeNetBox(root: root)
        try box.allow(mac: identity.device, key: identity.signer.publicKey)
        let local = FakeTailnet()
        local.addBox(key: box.nodeKey)
        local.held.withLock { $0.dial = { _ in try box.accept(.tailnet) } }
        let id = box.device.uuidString.lowercased()
        directory.upsert(.init(
            device: box.device, name: "box-1", ssh: "mybox", nodeKey: box.nodeKey, identityKey: box.identity.publicKey, enrolled: true, rekeyed: true, on: true))
        let support = root.appendingPathComponent("Kore")
        let book = DeviceBook(url: support.appendingPathComponent("net/devices.json"))
        let phone = Self.phone()
        try book.update { $0 = [phone] }

        let clock = VirtualClock()
        let dials = Dials()
        let connection = HostConnection(alias: id, grant: "laptop", cache: HostCache(alias: id, root: support.appendingPathComponent("hosts"))) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            dials.made.send(dials.hosts.count - 1)
            return client
        }
        connection.sleep = clock.sleep
        let (switcher, settled) = netSwitch(defaults, root: root, directory: directory, connections: { [connection] }) {
            fakeEnv(.state(.running), local: local, box: box, root: root, defaults: defaults, calls: EnvCalls(), secrets: secrets)
        }
        connection.router = switcher
        switcher.set(true)
        #expect(await arrives(settled) { $0 == "chose" })

        let ups = links(connection)
        connection.retain()
        #expect(await arrives(settled) { $0 == "repin" })
        try #require(await arrives(dials.made))
        let ssh = try #require(dials.hosts.first)
        #expect(connection.route.map { !$0.isNet } == true && connection.grant == "laptop" && box.dialled.isEmpty)
        #expect(directory.all[id]?.enrolled == false)
        await welcome112(ssh)
        #expect(await arrives(ups) { $0 })
        var node = box.node
        node.enrolled = identity.device
        ssh.send(json: try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(node)) as? [String: Any]))
        #expect(await arrives(settled) { $0.hasPrefix("enroll") })
        #expect(await arrives(ups) { $0 })
        #expect(connection.isOnline && connection.route == .net && box.dialled == [.tailnet])
        let entry = try #require(directory.all[id])
        #expect(entry.enrolled && entry.rekeyed && entry.nodeKey == box.nodeKey)
        let pin = try #require(try book.record(box.device))
        #expect(pin.identityKey == box.identity.publicKey && pin.nodeKeys == [box.nodeKey] && pin.userId == 7)
        #expect(try book.record(phone.id) != nil)
        connection.release()
        switcher.set(false)
    }

    @Test func theRowSaysReconnectingWhileTheUpgradeRunsAgain() async throws {
        let gate = Feed<Int>()
        let shell = BoxUpgradeShell(
            upgrade: { _, _, _, _ in
                _ = await gate.next()
                return FakeUpgradeShell.report(["error": "tailscale stopped", "state": "needs you"], exit: 2)
            },
            push: { _, _ in nil })
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let directory = NodeDirectory(defaults: defaults)
        let box = FakeNetBox(root: root)
        let local = FakeTailnet()
        local.addBox(key: box.nodeKey)
        let (switcher, settled) = netSwitch(defaults, root: root, directory: directory) {
            fakeEnv(.state(.running), local: local, box: box, root: root, defaults: defaults, calls: EnvCalls())
        }
        switcher.set(true)
        #expect(await arrives(settled) { $0 == "chose" })
        let alias = "rp-\(UUID().uuidString.prefix(6).lowercased())"
        directory.upsert(.init(device: box.device, name: "box-1", ssh: alias, nodeKey: box.nodeKey, identityKey: box.identity.publicKey, enrolled: true, on: true))
        let dials = Dials()
        let connection = HostConnection(alias: alias, grant: "MacBook", cache: HostCache(alias: alias, root: root)) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            dials.made.send(dials.hosts.count - 1)
            return client
        }
        connection.router = switcher
        connection.sleep = VirtualClock().sleep
        let upgrades = BoxUpgrades()
        upgrades.net = { switcher }
        upgrades.directory = directory
        upgrades.shell = shell
        upgrades.sleep = VirtualClock().sleep
        upgrades.want = "0.2.3"
        upgrades.link = { _ in connection }
        switcher.upgrades = upgrades

        connection.retain()
        #expect(await holds { upgrades.facts(alias)?.working == "Reconnecting \(alias)… · checking" })
        #expect(upgrades.started == 1 && directory.entry(forKey: alias)?.enrolled == false)
        #expect(await arrives(dials.made))
        #expect(box.dialled.isEmpty)
        gate.send(1)
        #expect(await holds { upgrades.running(alias) == nil })
        connection.release()
        switcher.set(false)
    }
}
