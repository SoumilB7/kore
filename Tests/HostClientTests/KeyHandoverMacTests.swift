import Foundation
import HostClient
import KoreNet
import KoreTrust
import LinkProtocol
import Synchronization
import Tailnet
import Testing
import src

@MainActor
@Suite("mac key handover", .serialized, .timeLimit(.minutes(1)))
struct KeyHandoverMacTests {
    static func earlierMac(_ defaults: UserDefaults) throws -> (MemorySecrets, MacIdentity, old: SoftwareIdentity) {
        let secrets = MemorySecrets()
        let old = SoftwareIdentity()
        try secrets.write(old.raw, MacIdentity.identityAccount)
        return (secrets, try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults), old)
    }

    @Test func eachPeerIsProvedToWithTheKeyItHoldsAndThatIsKept() throws {
        let defaults = suite()
        let (secrets, identity, old) = try Self.earlierMac(defaults)
        let handover = try #require(identity.handover)
        let box = UUID(), phone = UUID()
        #expect(identity.signer.publicKey == old.publicKey && identity.fileKey?.raw == old.raw)
        #expect(handover.signer(for: box).publicKey == old.publicKey && handover.waits(box))
        let ask = try handover.ask(at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(ask.handover.oldKey == old.publicKey && ask.handover.newKey == handover.new.publicKey && ask.handover.device == identity.device)
        handover.taken(by: box)
        #expect(handover.signer(for: box).publicKey == handover.new.publicKey && handover.signer(for: phone).publicKey == old.publicKey)
        let again = try #require(try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults).handover)
        #expect(again.moved == [box] && again.new.publicKey == handover.new.publicKey)
        let local = NetLocal(device: identity.device, kind: .mac, nodeKey: "nodekey:mac", signer: identity.signer)
        #expect(local.signer(for: box).publicKey == handover.new.publicKey && local.signer(for: phone).publicKey == old.publicKey)
    }

    @Test func theOldKeyGoesOnceEveryDeviceTookTheNewOne() throws {
        let defaults = suite()
        let (secrets, identity, _) = try Self.earlierMac(defaults)
        let handover = try #require(identity.handover)
        let box = UUID(), phone = UUID()
        #expect(identity.finished(peers: [], secrets: secrets).handover != nil)
        #expect(identity.finished(peers: [identity.device], secrets: secrets).handover != nil)
        handover.taken(by: box)
        let waiting = identity.finished(peers: [box, phone, identity.device], secrets: secrets)
        #expect(waiting.handover != nil && waiting.signsWithFileKey)
        #expect(try secrets.read(MacIdentity.identityAccount) != nil)
        handover.taken(by: phone)
        let done = identity.finished(peers: [box, phone, identity.device], secrets: secrets)
        #expect(done.handover == nil && !done.signsWithFileKey && done.signer.publicKey == handover.new.publicKey)
        #expect(try secrets.read(MacIdentity.identityAccount) == nil)
        #expect(try secrets.read(MacKeyHandover.account) == nil)
        let next = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
        #expect(next.handover == nil && next.signer.publicKey == handover.new.publicKey && next.fileKey == nil)
    }

    @Test func onlyTheEnclaveKeyAloneIsSaidToBeOne() throws {
        let fresh = try MacIdentity.loadOrCreate(secrets: MemorySecrets(), defaults: suite())
        #expect(MacIdentity.isEnclave(fresh.signer) && !fresh.signsWithFileKey)
        let (_, mid, _) = try Self.earlierMac(suite())
        #expect(!MacIdentity.isEnclave(mid.signer))
        let file = try MacIdentity.loadOrCreate(secrets: MemorySecrets(enclave: nil), defaults: suite())
        #expect(!MacIdentity.isEnclave(file.signer))
    }

    @Test func aKeyChangeABoxTellsIsOneLineInDevices() async throws {
        let changes = KeyChanges()
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let mac = UUID()
        changes.heard(RekeyWire.Changed(device: mac, name: "MacBook", at: at))
        changes.heard(RekeyWire.Changed(device: mac, name: "MacBook", at: at.addingTimeInterval(2)))
        let utc = TimeZone(identifier: "UTC")!
        #expect(changes.lines(now: at.addingTimeInterval(60), zone: utc) == ["MacBook's key changed at 08:00. If this wasn't you, remove it."])
        #expect(changes.lines(now: at.addingTimeInterval(86400 + 1), zone: utc).isEmpty)
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let dials = Dials()
        let connection = HostConnection(alias: "told-box", cache: HostCache(alias: "told-box", root: root.appendingPathComponent("hosts"))) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            dials.made.send(dials.hosts.count - 1)
            return client
        }
        connection.sleep = VirtualClock().sleep
        let up = links(connection)
        connection.retain()
        guard let host = await bounded(10, { await dials.next() }) else { return #expect(Bool(false), "no dial") }
        await welcome112(host)
        #expect(await bounded { await up.next() } == true)
        let other = UUID()
        host.send(json: try #require(try JSONSerialization.jsonObject(with: DevicesWire.encode(RekeyWire.Changed(device: other, name: "Studio", at: Date()))) as? [String: Any]))
        #expect(await bounded {
            while !KeyChanges.shared.heard.contains(where: { $0.device == other }) { await Task.yield() }
            return true
        } == true)
        connection.release()
    }

    @Test func aTakenOverBoxSaysSoPlainly() {
        let mac = UUID(uuidString: "0009A0E9-0000-0000-0000-000000000000")!
        #expect(KoreNetSwitch.takenOverLine("mybox", mac: mac) == "mybox now trusts another key for this Mac. If this wasn't you, on mybox run kore-host devices remove '0009 a0e9'")
    }

    @Test func aRekeyedByeDialsAgainAtOnce() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let dials = Dials()
        let connection = HostConnection(alias: "rekeyed-box", cache: HostCache(alias: "rekeyed-box", root: root.appendingPathComponent("hosts"))) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            dials.made.send(dials.hosts.count - 1)
            return client
        }
        connection.sleep = VirtualClock().sleep
        let up = links(connection)
        connection.retain()
        guard let first = await bounded(10, { await dials.next() }) else { return #expect(Bool(false), "no first dial") }
        await welcome112(first)
        #expect(await bounded { await up.next() } == true)
        first.send(.bye(.rekeyed))
        guard let second = await bounded(10, { await dials.next() }) else { return #expect(Bool(false), "no dial after bye rekeyed") }
        await welcome112(second)
        #expect(await bounded { await up.next { $0 } } == true)
        #expect(connection.phase != .refused(.auth) && dials.hosts.count == 2)
        connection.release()
    }
}

extension NetUpgradeTests {
    @Test(arguments: [true, false]) func aBoxOnKoreNetIsHandedOverOrSaysToUpdate(_ takes: Bool) async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let (secrets, identity, old) = try KeyHandoverMacTests.earlierMac(defaults)
        let new = try #require(identity.handover).new
        let alias = "hand-\(UUID().uuidString.prefix(6).lowercased())"
        let directory = NodeDirectory(defaults: defaults)
        let before = NodeDirectory.shared
        NodeDirectory.shared = directory
        defer { NodeDirectory.shared = before }
        defaults.set([alias], forKey: "boxHosts")
        defaults.set("laptop", forKey: "boxGrant." + alias)

        let box = FakeNetBox(root: root)
        if takes { box.caps.append(RekeyWire.cap) }
        let local = FakeTailnet()
        local.addBox(key: box.nodeKey)
        local.held.withLock { $0.dial = { _ in try box.accept(.tailnet) } }
        let support = root.appendingPathComponent("Kore")
        let hosts = support.appendingPathComponent("hosts")
        let env = { fakeEnv(.state(.running), local: local, box: box, root: root, defaults: defaults, calls: EnvCalls(), secrets: secrets) }
        let dials = Dials()
        let connection = HostConnection(alias: alias, grant: "laptop", cache: HostCache(alias: alias, root: hosts)) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            dials.made.send(dials.hosts.count - 1)
            return client
        }
        connection.sleep = VirtualClock().sleep
        let switcher = KoreNetSwitch(
            defaults: defaults, directory: directory, rekeyer: NodeRekeyer(migration: NodeMigration(root: support, defaults: defaults)), global: false,
            connections: { [connection] }, environment: env)
        connection.router = switcher
        let settled = Feed<String>()
        switcher.settled = { settled.send($0) }
        switcher.set(true)
        #expect(await bounded { await settled.next { $0 == "chose" } } != nil)

        let ups = links(connection)
        connection.retain()
        guard let ssh = await bounded(10, { await dials.next() }) else { return #expect(Bool(false), "no SSH dial") }
        await welcome112(ssh)
        #expect(await bounded { await ups.next() } == true)
        ssh.send(json: try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(box.node)) as? [String: Any]))
        #expect(await bounded { await settled.next { $0.hasPrefix("enroll") } } == "enroll enrolled")

        if takes {
            #expect(await bounded { await settled.next { $0.hasPrefix("handover") } } == "handover ok")
            #expect(try box.book.record(identity.device)?.identityKey == new.publicKey)
            #expect(try box.book.record(identity.device)?.enclaveKey == true)
            #expect(await bounded { await box.accepted.next { $0 == 2 } } == 2)
            #expect(await bounded {
                while !box.established(2) { await Task.yield() }
                return true
            } == true)
            #expect(box.dialled == [.ssh, .tailnet, .tailnet], "\(box.dialled)")
            #expect(connection.keyNote == nil, "\(connection.keyNote ?? "")")
            #expect(try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults).handover?.moved == [box.device])
            let next = try NetIdentityBox().get(env())
            #expect(next.handover == nil && next.signer.publicKey == new.publicKey)
            #expect(try secrets.read(MacIdentity.identityAccount) == nil)
        } else {
            #expect(await bounded { await settled.next { $0.hasPrefix("handover") } } == "handover old")
            #expect(connection.keyNote == KoreNetSwitch.oldHostKeyLine && connection.isOnline)
            #expect(try box.book.record(identity.device)?.identityKey == old.publicKey)
            #expect(box.sent(RekeyWire.ask).isEmpty)
            #expect(try NetIdentityBox().get(env()).handover != nil)
        }
        connection.release()
        switcher.set(false)
    }
}

@MainActor
func bounded<T: Sendable>(_ seconds: Double = 10, _ body: @escaping @MainActor () async -> T) async -> T? {
    let once = Mutex(false)
    let first: @Sendable () -> Bool = { once.withLock { was in defer { was = true }; return !was } }
    return await withCheckedContinuation { (done: CheckedContinuation<T?, Never>) in
        Task { @MainActor in
            let value = await body()
            if first() { done.resume(returning: value) }
        }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if first() { done.resume(returning: nil) }
        }
    }
}
