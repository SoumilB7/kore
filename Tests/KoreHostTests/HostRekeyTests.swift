import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol

@Suite("box key handover", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct HostRekeyTests {
    func up(_ rig: NetRig, _ device: Device, route: Binding.Route = .tailnet) async throws -> Dialled {
        let dialled = try rig.dial(device, route: route)
        try await dialled.until { dialled.types.contains("snapshot") || dialled.closed != nil }
        #expect(dialled.up, "\(dialled.closed ?? "")")
        return dialled
    }

    func result(_ dialled: Dialled, _ id: String) async throws -> RekeyWire.Result {
        try await dialled.until { dialled.got.contains { DevicesWire.decode(RekeyWire.Result.self, $0)?.id == id } }
        return try #require(dialled.got.compactMap { DevicesWire.decode(RekeyWire.Result.self, $0) }.first { $0.id == id })
    }

    @Test func aMacsHandoverSwapsItsKeyAndItsLinksDialAgain() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let mac = Device("mac")
        try rig.allow(mac)
        let link = try await up(rig, mac)
        #expect(link.types.contains("welcome"))
        let revBefore = rig.store.rev
        let fresh = SoftwareIdentity()
        try link.sendRaw(DevicesWire.encode(try RekeyWire.Ask(id: "r1", device: mac.id, old: mac.key, new: fresh, at: rig.clock.now)))
        let done = try await result(link, "r1")
        #expect(done.ok && done.rev == revBefore + 1 && done.message == nil)
        #expect(try rig.store.book.record(mac.id)?.identityKey == fresh.publicKey)
        try await link.until { link.closed != nil }
        #expect(link.got.contains { (try? LinkMessage.decode($0)) == .bye(.rekeyed) })
        let id = mac.id.uuidString.lowercased()
        #expect(journal.audit("rekey").contains { $0.contains("device=\(id)") && $0.contains("how=handover") && $0.contains("old=") && $0.contains("new=") })
        #expect(!journal.audit("revoke").contains { $0.contains(id) })
        let stale = try rig.dial(mac)
        try await stale.until { stale.closed != nil }
        #expect(stale.closed == "bye unknown")
        var moved = mac
        moved.key = fresh
        let back = try await up(rig, moved)
        try back.sendRaw(DevicesWire.encode(try RekeyWire.Ask(id: "r2", device: mac.id, old: mac.key, new: fresh, at: rig.clock.now)))
        let again = try await result(back, "r2")
        #expect(again.ok && again.rev == done.rev && back.closed == nil)
    }

    @Test func aHandoverIsTakenOnceAndALaterChangeNeedsTheOwner() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac"), phone = Device("pixel", kind: .phone)
        try rig.allow(mac)
        try rig.allow(phone, issuedBy: mac.id)
        let link = try await up(rig, mac)
        let watching = try await up(rig, phone)
        let enclave = SoftwareIdentity()
        try link.sendRaw(DevicesWire.encode(try RekeyWire.Ask(id: "r1", device: mac.id, old: mac.key, new: enclave, at: rig.clock.now)))
        #expect(try await result(link, "r1").ok)
        #expect(try rig.store.book.record(mac.id)?.enclaveKey == true)
        func told(_ dialled: Dialled) -> [RekeyWire.Changed] { dialled.got.compactMap { DevicesWire.decode(RekeyWire.Changed.self, $0) }.filter { $0.t == RekeyWire.changed } }
        try await watching.until { !told(watching).isEmpty }
        #expect(told(watching).map(\.device) == [mac.id] && told(watching).first?.name == mac.name)
        #expect(HostRekeys.lines(rig.rig.paths, now: rig.clock.now).first?.hasSuffix("If this wasn't you, remove it.") == true)
        var moved = mac
        moved.key = enclave
        let back = try await up(rig, moved)
        let other = SoftwareIdentity()
        try back.sendRaw(DevicesWire.encode(try RekeyWire.Ask(id: "r2", device: mac.id, old: enclave, new: other, at: rig.clock.now)))
        let refused = try await result(back, "r2")
        #expect(!refused.ok && refused.message?.hasPrefix(RekeyWire.Refusal.ownerNeeded.description) == true)
        #expect(refused.message?.contains("kore-host devices rekey \(DeviceRecord.code(mac.id))") == true)
        #expect(try rig.store.book.record(mac.id)?.identityKey == enclave.publicKey && back.closed == nil)
        #expect(HostRekeys.asked(rig.rig.paths).map(\.newKey) == [other.publicKey])
        try rig.store.book.swapKey(mac.id, from: enclave.publicKey, to: other.publicKey, enclave: true)
        HostRekeys.note(mac.name, grant: "", at: rig.clock.now.addingTimeInterval(1), paths: rig.rig.paths, how: "console", device: mac.id)
        rig.rig.host.devicesChanged()
        try await back.until { back.closed != nil }
        #expect(back.got.contains { (try? LinkMessage.decode($0)) == .bye(.rekeyed) })
        try await watching.until { told(watching).count == 2 }
    }

    @Test func aMacEnrolledWithItsEnclaveKeyTakesNoHandover() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        try rig.allow(mac)
        try rig.store.book.update { devices in for i in devices.indices where devices[i].id == mac.id { devices[i].enclaveKey = true } }
        let link = try await up(rig, mac)
        try link.sendRaw(DevicesWire.encode(try RekeyWire.Ask(id: "e", device: mac.id, old: mac.key, new: SoftwareIdentity(), at: rig.clock.now)))
        #expect(try await result(link, "e").message?.hasPrefix(RekeyWire.Refusal.ownerNeeded.description) == true)
        #expect(try rig.store.book.record(mac.id)?.identityKey == mac.key.publicKey)
        let said = PendingDevice(
            nodeKey: "nodekey:m2", device: UUID(), name: "Mac2", kind: .mac, identityKey: SoftwareIdentity().publicKey, userId: 7, tags: [],
            fqdn: "m2.", login: "me", enclaveKey: true, at: rig.clock.now)
        #expect(try DeviceStore.record(from: said, at: rig.clock.now).enclaveKey == true)
        var pixel = said
        pixel.kind = .phone
        #expect(try DeviceStore.record(from: pixel, at: rig.clock.now).enclaveKey == nil)
    }

    @Test func onlyTheDeviceItselfOverKoreNetAndNeverOnAGrant() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac"), other = Device("desk")
        try rig.allow(mac)
        try rig.allow(other)
        let desk = try await up(rig, other)
        try desk.sendRaw(DevicesWire.encode(try RekeyWire.Ask(id: "x", device: mac.id, old: mac.key, new: SoftwareIdentity(), at: rig.clock.now)))
        let refused = try await result(desk, "x")
        #expect(!refused.ok && refused.message == RekeyWire.Refusal.notThatDevice.description)
        #expect(try rig.store.book.record(mac.id)?.identityKey == mac.key.publicKey)
        let ssh = try await up(rig, mac, route: .ssh)
        try ssh.sendRaw(DevicesWire.encode(try RekeyWire.Ask(id: "s", device: mac.id, old: mac.key, new: SoftwareIdentity(), at: rig.clock.now)))
        #expect(try await result(ssh, "s").message == RekeyWire.Refusal.notThatDevice.description)
        #expect(try rig.store.book.record(mac.id)?.identityKey == mac.key.publicKey)
    }

    @Test func aMacWhoseClockIsOffIsToldSo() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let mac = Device("mac")
        try rig.allow(mac)
        let link = try await up(rig, mac)
        try link.sendRaw(DevicesWire.encode(try RekeyWire.Ask(id: "c", device: mac.id, old: mac.key, new: SoftwareIdentity(), at: rig.clock.now.addingTimeInterval(-420))))
        let off = try await result(link, "c")
        #expect(!off.ok && off.message == "This Mac's clock is off by 7 min behind; set it right and try again.")
        #expect(try rig.store.book.record(mac.id)?.identityKey == mac.key.publicKey && link.closed == nil)
        #expect(journal.audit("deny").contains { $0.contains(mac.id.uuidString.lowercased()) && $0.contains("clock") })
    }

    @Test func theWelcomeSaysTheBoxTakesHandovers() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        try rig.allow(mac)
        let link = try await up(rig, mac)
        let welcome = link.got.compactMap { try? LinkMessage.decode($0) }.compactMap { if case .welcome(let w) = $0 { w } else { nil } }.first
        #expect(welcome?.caps.contains(RekeyWire.cap) == true)
    }
}
