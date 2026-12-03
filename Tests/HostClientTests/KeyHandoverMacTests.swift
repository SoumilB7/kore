import Foundation
import HostClient
import KoreNet
import KoreTrust
import LinkProtocol
import Synchronization
import Tailnet
import Testing
import src

/// RC1 from the Mac's side: a Mac with an earlier file key proves itself to each device with the
/// key that device holds, hands each box over to its enclave key on KoreNet (both keys signing),
/// says which old kore-host can't take it, and lets the old key go once every device has.
@MainActor
@Suite("mac key handover", .serialized, .timeLimit(.minutes(1)))
struct KeyHandoverMacTests {
    /// A Mac from before 0.3.12: its key a file, an enclave key made beside it.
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
        // What this Mac gives out as its own is still the old key; every peer is proved to with it.
        #expect(identity.signer.publicKey == old.publicKey && identity.fileKey?.raw == old.raw)
        #expect(handover.signer(for: box).publicKey == old.publicKey && handover.waits(box))
        let ask = try handover.ask(at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(ask.handover.oldKey == old.publicKey && ask.handover.newKey == handover.new.publicKey && ask.handover.device == identity.device)
        handover.taken(by: box)
        #expect(handover.signer(for: box).publicKey == handover.new.publicKey && handover.signer(for: phone).publicKey == old.publicKey)
        // Kept: the next run signs to the box with the new key too.
        let again = try #require(try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults).handover)
        #expect(again.moved == [box] && again.new.publicKey == handover.new.publicKey)
        // The NetSession signs per peer through it.
        let local = NetLocal(device: identity.device, kind: .mac, nodeKey: "nodekey:mac", signer: identity.signer)
        #expect(local.signer(for: box).publicKey == handover.new.publicKey && local.signer(for: phone).publicKey == old.publicKey)
    }

    /// The old key goes only once every device in the book took the new one, at the next read.
    @Test func theOldKeyGoesOnceEveryDeviceTookTheNewOne() throws {
        let defaults = suite()
        let (secrets, identity, _) = try Self.earlierMac(defaults)
        let handover = try #require(identity.handover)
        let box = UUID(), phone = UUID()
        // An empty book (nothing listed, or only itself): kept, whatever was taken.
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
        // Read again: the enclave key alone, nothing to hand over.
        let next = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
        #expect(next.handover == nil && next.signer.publicKey == handover.new.publicKey && next.fileKey == nil)
    }

    /// What a Mac's enroll and its record for phones say of its key (R1-N1): only the enclave key
    /// alone is one; a Mac mid handover, or with a file key, says file.
    @Test func onlyTheEnclaveKeyAloneIsSaidToBeOne() throws {
        let fresh = try MacIdentity.loadOrCreate(secrets: MemorySecrets(), defaults: suite())
        #expect(MacIdentity.isEnclave(fresh.signer) && !fresh.signsWithFileKey)
        let (_, mid, _) = try Self.earlierMac(suite())
        #expect(!MacIdentity.isEnclave(mid.signer))
        let file = try MacIdentity.loadOrCreate(secrets: MemorySecrets(enclave: nil), defaults: suite())
        #expect(!MacIdentity.isEnclave(file.signer))
    }

    /// A box's word that a Mac's key changed: one plain line in Devices, once however many boxes
    /// say it, for a day.
    @Test func aKeyChangeABoxTellsIsOneLineInDevices() async throws {
        let changes = KeyChanges()
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let mac = UUID()
        changes.heard(RekeyWire.Changed(device: mac, name: "MacBook", at: at))
        changes.heard(RekeyWire.Changed(device: mac, name: "MacBook", at: at.addingTimeInterval(2)))
        let utc = TimeZone(identifier: "UTC")!
        #expect(changes.lines(now: at.addingTimeInterval(60), zone: utc) == ["MacBook's key changed at 08:00. If this wasn't you, remove it."])
        #expect(changes.lines(now: at.addingTimeInterval(86400 + 1), zone: utc).isEmpty)
        // Over a box's link: heard by Kore's store.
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

    /// The box took this Mac's key: `bye rekeyed` dials straight back, never refused.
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

/// The handover end to end (RC1), in the upgrade suite: both swap `NodeDirectory.shared`, so they
/// never run at once.
extension NetUpgradeTests {
    /// A box enrolled with the old key, on KoreNet: handed over, its link back on the new key;
    /// the next run lets the old key go. A box whose kore-host can't take it says to update it.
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

        // Over SSH first: enrolled there with the key this Mac gives out (the old one), then on KoreNet.
        let ups = links(connection)
        connection.retain()
        guard let ssh = await bounded(10, { await dials.next() }) else { return #expect(Bool(false), "no SSH dial") }
        await welcome112(ssh)
        #expect(await bounded { await ups.next() } == true)
        ssh.send(json: try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(box.node)) as? [String: Any]))
        #expect(await bounded { await settled.next { $0.hasPrefix("enroll") } } == "enroll enrolled")

        if takes {
            #expect(await bounded { await settled.next { $0.hasPrefix("handover") } } == "handover ok")
            // The box holds the new key; the link came back proving it, on the tailnet again.
            #expect(try box.book.record(identity.device)?.identityKey == new.publicKey)
            #expect(try box.book.record(identity.device)?.enclaveKey == true)
            #expect(await bounded { await box.accepted.next { $0 == 2 } } == 2)
            // Its third session (the redial) proves the new key: the box's book takes nothing else.
            #expect(await bounded {
                while !box.established(2) { await Task.yield() }
                return true
            } == true)
            #expect(box.dialled == [.ssh, .tailnet, .tailnet], "\(box.dialled)")
            #expect(connection.keyNote == nil, "\(connection.keyNote ?? "")")
            #expect(try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults).handover?.moved == [box.device])
            // The book holds only that box: the next run lets the old key go.
            let next = try NetIdentityBox().get(env())
            #expect(next.handover == nil && next.signer.publicKey == new.publicKey)
            #expect(try secrets.read(MacIdentity.identityAccount) == nil)
        } else {
            #expect(await bounded { await settled.next { $0.hasPrefix("handover") } } == "handover old")
            #expect(connection.keyNote == KoreNetSwitch.oldHostKeyLine && connection.isOnline)
            #expect(try box.book.record(identity.device)?.identityKey == old.publicKey)
            #expect(box.sent(RekeyWire.ask).isEmpty)
            // The old key stays while that box holds it.
            #expect(try NetIdentityBox().get(env()).handover != nil)
        }
        connection.release()
        switcher.set(false)
    }
}

/// `body`'s value, or nil when it hasn't come within `seconds`: a step that never comes fails the
/// test at once instead of holding the run (the feeds' waits don't end on cancellation).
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
