import Foundation
import HostClient
import KoreNet
import KoreTrust
@testable import LinkProtocol
import Tailnet
import Testing

@testable import KoreLink
@testable import KoreUI

/// Link security (0.3.12) on the Mac's side. In `MacNetTests`' suite: its rigs share
/// `NetAudit.watch`, so they run one at a time.
extension MacNetTests {
    /// RC2 (LS1-2): Allow on a box waiting at a box makes a record that only reads, the box's own
    /// cap, never run (which a box turns into terminals, raw calls and pushed builds).
    @Test func allowingABoxWaitingAtABoxGivesItReadOnly() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        let devices = MacNetDevices { rig.net }
        let box = PendingDevice(
            nodeKey: "nodekey:b4", device: UUID(), name: "box-4", kind: .box, identityKey: SoftwareIdentity().publicKey, userId: 7, tags: [],
            fqdn: "box-4.tail.ts.net.", login: "me@example.com", at: Date())
        devices.ask(PendingRow(device: box, box: "mybox", at: "mybox"))
        await rig.cards.next()
        rig.asks.answer(true)
        let id = try #require(box.device)
        let record = try #require(try rig.host.book.record(id))
        #expect(record.kind == .box && record.abilities == [.read] && record.owner == false)
        #expect(rig.pushed.last?.first { $0.id == record.id }?.abilities == [.read])
    }
}

/// RC3 on the Mac: a removal is noted in the book and travels to every box, a Mac's too; Devices
/// says which box hasn't taken it yet, or can't (an older kore-host).
extension MacNetCatchUpTests {
    func secondMac(_ rig: MacRig) throws -> DeviceRecord {
        let record = DeviceRecord(
            id: UUID(), name: "Studio", kind: .mac, abilities: [.read, .ask, .run], owner: true, identityKey: SoftwareIdentity().publicKey,
            nodeKeys: ["nodekey:studio"], userId: 7, fqdn: "studio.tail.ts.net.", added: Date())
        try rig.host.book.update { $0.append(record) }
        return record
    }

    @Test func aRemovedMacTravelsToTheBoxesAndDevicesSaysUntilEachTookIt() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        let studio = try secondMac(rig)
        let devices = MacNetDevices { rig.net }
        devices.remove(studio.id)
        #expect(try rig.host.book.read().removed.map(\.id) == [studio.id])
        #expect(devices.untold == ["Studio removed · mybox not told yet"])
        // A 0.3.12 box: the push names it, at this book's rev.
        let link = FakeBoxLink(box: box, rev: 2)
        link.takesVouch = true
        rig.net.catchUp(link)
        let set = try #require(link.posted.last)
        let rev = try rig.host.book.read().rev
        #expect(set.removed?.map(\.id) == [studio.id] && set.rev == rev)
        ok(link, rev: 3, rig)
        #expect(devices.untold.isEmpty)
    }

    @Test func anOlderBoxCantTakeAMacsRemovalAndDevicesSaysSo() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        let studio = try secondMac(rig)
        let devices = MacNetDevices { rig.net }
        devices.remove(studio.id)
        // 0.3.11: no `devices.vouch`, so no `removed` and no rev on the wire (it'd ignore them).
        let link = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(link)
        let set = try #require(link.posted.last)
        #expect(set.removed == nil && set.rev == 0)
        ok(link, rev: 3, rig)
        #expect(devices.untold == ["Studio removed · mybox needs an update to take it"])
    }
}
