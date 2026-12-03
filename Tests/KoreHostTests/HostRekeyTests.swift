import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol

/// A device's signed key handover at the box (RC1, `device.rekey`): taken only from the device
/// itself over KoreNet, its links end `bye rekeyed`, and only the new key gets in after.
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
        // Its link ends, said as a rekey (never a revoke).
        try await link.until { link.closed != nil }
        #expect(link.got.contains { (try? LinkMessage.decode($0)) == .bye(.rekeyed) })
        let id = mac.id.uuidString.lowercased()
        #expect(journal.audit("rekey").contains { $0.contains("device=\(id)") && $0.contains("how=handover") && $0.contains("old=") && $0.contains("new=") })
        #expect(!journal.audit("revoke").contains { $0.contains(id) })
        // The old key no longer gets in; the new one does, with nothing else asked.
        let stale = try rig.dial(mac)
        try await stale.until { stale.closed != nil }
        #expect(stale.closed == "bye unknown")
        var moved = mac
        moved.key = fresh
        let back = try await up(rig, moved)
        // Sent again (its answer lost): ok, nothing changes.
        try back.sendRaw(DevicesWire.encode(try RekeyWire.Ask(id: "r2", device: mac.id, old: mac.key, new: fresh, at: rig.clock.now)))
        let again = try await result(back, "r2")
        #expect(again.ok && again.rev == done.rev && back.closed == nil)
    }

    @Test func onlyTheDeviceItselfOverKoreNetAndNeverOnAGrant() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac"), other = Device("desk")
        try rig.allow(mac)
        try rig.allow(other)
        // Another owner Mac sends the first Mac's handover (it had both keys): refused.
        let desk = try await up(rig, other)
        try desk.sendRaw(DevicesWire.encode(try RekeyWire.Ask(id: "x", device: mac.id, old: mac.key, new: SoftwareIdentity(), at: rig.clock.now)))
        let refused = try await result(desk, "x")
        #expect(!refused.ok && refused.message == RekeyWire.Refusal.notThatDevice.description)
        #expect(try rig.store.book.record(mac.id)?.identityKey == mac.key.publicKey)
        // Over SSH, proven by its own key: still refused (a grant isn't KoreNet's proof).
        let ssh = try await up(rig, mac, route: .ssh)
        try ssh.sendRaw(DevicesWire.encode(try RekeyWire.Ask(id: "s", device: mac.id, old: mac.key, new: SoftwareIdentity(), at: rig.clock.now)))
        #expect(try await result(ssh, "s").message == RekeyWire.Refusal.notThatDevice.description)
        #expect(try rig.store.book.record(mac.id)?.identityKey == mac.key.publicKey)
    }

    /// The Mac's clock 7 minutes behind: refused, and the answer says so.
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

    /// The welcome lists the cap to a full link, so a Mac knows the box takes it.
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
