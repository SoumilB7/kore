import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol

@Suite("box trust", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct BoxTrustTests {
    func up(_ rig: NetRig, _ device: Device, route: Binding.Route = .tailnet) async throws -> Dialled {
        let dialled = try rig.dial(device, route: route)
        try await dialled.until { dialled.types.contains("snapshot") || dialled.closed != nil }
        #expect(dialled.up, "\(dialled.closed ?? "")")
        return dialled
    }

    func result(_ dialled: Dialled, _ id: String) async throws -> DevicesWire.Result {
        func all() -> [DevicesWire.Result] { dialled.got.compactMap { DevicesWire.decode(DevicesWire.Result.self, $0) } }
        try await dialled.until { all().contains { $0.id == id } }
        return try #require(all().first { $0.id == id })
    }

    @Test func aRemovalHereIsAllowedAgainOnlyByTheOwnersSignedReallow() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let mac = Device("mac"), phone = Device("pixel", kind: .phone)
        try rig.allow(mac)
        let pixel = rig.record(phone, issuedBy: mac.id)
        try rig.store.book.update { $0.append(pixel) }
        let box = try #require(rig.rig.host.serviceMachine)
        _ = try rig.store.remove(DeviceRecord.code(phone.id))
        let link = try await up(rig, mac)
        try link.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "p1", rev: 0, records: [pixel], merge: true)))
        let pushed = try await result(link, "p1")
        #expect(pushed.ok && pushed.revoked?.map(\.id) == [phone.id] && pushed.revoked?.first?.epoch == 1)
        #expect(try rig.store.book.record(phone.id) == nil)
        let approver = SoftwareIdentity()
        func ask(_ id: String, epoch: Int = 1, key: SoftwareIdentity) throws -> Data {
            DevicesWire.encode(Reallow.Ask(id: id, device: phone.id, epoch: epoch, signature: try key.sign(Reallow.digest(box: box, device: phone.id, epoch: epoch))))
        }
        try link.sendRaw(try ask("r1", key: approver))
        let first = try await result(link, "r1")
        #expect(!first.ok && first.message?.contains("kore-host devices allow \(DeviceRecord.code(phone.id))") == true, "\(first.message ?? "")")
        try rig.store.book.update { devices in for i in devices.indices where devices[i].id == mac.id { devices[i].approvalKey = approver.publicKey } }
        try link.sendRaw(try ask("r2", key: mac.key))
        #expect(try await result(link, "r2").ok == false)
        let tablet = Device("tablet", kind: .phone)
        try rig.allow(tablet, issuedBy: mac.id)
        let phoneLink = try await up(rig, tablet)
        try phoneLink.sendRaw(try ask("r3", key: approver))
        #expect(try await result(phoneLink, "r3").ok == false)
        try link.sendRaw(try ask("r4", key: approver))
        let taken = try await result(link, "r4")
        #expect(taken.ok, "\(taken.message ?? "")")
        #expect(try rig.store.book.revocations().epoch == 2 && rig.store.book.revoked().isEmpty)
        #expect(journal.audit("reallow").contains { $0.contains(phone.id.uuidString.lowercased()) && $0.contains("epoch=1") })
        try link.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "p2", rev: 0, records: [pixel], merge: true)))
        let back = try await result(link, "p2")
        let returned = try rig.store.book.record(phone.id)
        #expect(back.ok && back.revoked == nil && returned != nil)
        _ = try rig.store.remove(DeviceRecord.code(phone.id))
        try link.sendRaw(try ask("r5", key: approver))
        #expect(try await result(link, "r5").message == "It was removed here again since: allow it again from its newest removal.")
        #expect(try rig.store.book.record(phone.id) == nil)
    }
}
