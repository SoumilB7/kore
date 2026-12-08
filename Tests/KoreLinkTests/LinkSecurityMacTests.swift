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

    /// H1 on the Mac: a box that keeps out a phone this Mac still holds (removed on its console)
    /// says so, and Devices shows it until this Mac removes it too.
    @Test func aPhoneRemovedOnTheBoxShowsInDevices() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        let pixel = Phone()
        try rig.allow(pixel)
        let devices = MacNetDevices { rig.net }
        let link = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(link)
        let set = try #require(link.posted.last)
        rig.net.took(DevicesWire.Result(id: set.id, ok: true, rev: 3, revoked: [.init(id: pixel.id, at: Date())]))
        #expect(devices.untold == ["Pixel 9 removed on mybox · remove it here too"])
        devices.remove(pixel.id)
        #expect(!devices.untold.contains { $0.contains("removed on") })
    }

    /// S5: a box whose book is its own names a device removed there with its removal's epoch.
    /// Devices shows it with Allow again: Touch ID signs a re-allow with this Mac's approval key
    /// over the box, the device and that epoch, sent to that box; taken, the line goes and the next
    /// push carries the record back; refused, the line says why. A box that isn't linked, or this
    /// Mac with no approval key, says so on the line and sends nothing.
    @Test func aPhoneRemovedOnABoxIsAllowedAgainWithTouchID() async throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        let pixel = Phone()
        try rig.allow(pixel)
        let devices = MacNetDevices { rig.net }
        let link = FakeBoxLink(box: box, rev: 2)
        rig.net.boxLinks = { [link] }
        rig.net.catchUp(link)
        let set = try #require(link.posted.last)
        rig.net.took(DevicesWire.Result(id: set.id, ok: true, rev: 3, revoked: [.init(id: pixel.id, at: Date(), epoch: 4)]))
        let kept = try #require(devices.keptOut.first)
        #expect(devices.keptOut.count == 1 && kept.line == "Pixel 9 removed on mybox" && kept.epoch == 4 && kept.device == pixel.id && kept.box == box.id)
        #expect(!devices.untold.contains { $0.contains("removed on") })
        let approver = SoftwareIdentity()
        let saved = MacNet.reallowSigner
        defer { MacNet.reallowSigner = saved }
        // An older box (no `box-trust`): nothing sent, the line says why.
        MacNet.reallowSigner = { approver }
        await rig.net.allowAgain(kept)
        #expect(link.reallows.isEmpty && devices.keptOut.first?.note == "mybox isn't connected now")
        // No approval key on this Mac: nothing sent.
        link.takesReallow = true
        MacNet.reallowSigner = { nil }
        await rig.net.allowAgain(kept)
        #expect(link.reallows.isEmpty && devices.keptOut.first?.note?.contains("console") == true)
        // Signed with the approval key, over this box, the device and the epoch.
        MacNet.reallowSigner = { approver }
        await rig.net.allowAgain(kept)
        let ask = try #require(link.reallows.last)
        #expect(ask.device == pixel.id && ask.epoch == 4)
        #expect(IdentityProof.verify(try #require(Data(base64Encoded: ask.sig)), over: Reallow.digest(box: box.id, device: pixel.id, epoch: 4), key: approver.publicKey))
        // Refused: the line says the box's word.
        rig.net.took(DevicesWire.Result(id: ask.id, ok: false, rev: 3, message: "It was removed here again since: allow it again from its newest removal."))
        #expect(devices.keptOut.first?.note == "It was removed here again since: allow it again from its newest removal.")
        // Taken: the line goes, and a push goes at once with the phone.
        await rig.net.allowAgain(kept)
        let again = try #require(link.reallows.last)
        let pushes = link.posted.count
        rig.net.took(DevicesWire.Result(id: again.id, ok: true, rev: 3))
        #expect(devices.keptOut.isEmpty)
        #expect(link.posted.count == pushes + 1 && link.posted.last?.records.contains { $0.id == pixel.id } == true)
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

/// RC4 on the Mac: Allow cards show the device's key print, and a name that reads like another
/// device's, or hides characters, gets no card at all.
extension MacNetTests {
    @Test func aPhonesCardShowsItsKeyPrint() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        rig.net.openAddWindow()
        let pixel = Phone()
        let end = try rig.dial(pixel, enroll: true)
        #expect(await rig.cards.next() == "Pixel 9 wants to join")
        let card = try #require(rig.shown.first)
        #expect(card.key == pixel.key.publicKey)
        #expect(KeyPrint.groups(pixel.key.publicKey).count == 14)
        rig.asks.answer(false)
        #expect(await end.closed() == "bye refused")
    }

    @Test func aLookalikeNameGetsNoCard() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        try rig.allow(Phone())
        rig.net.openAddWindow()
        for (i, name) in ["Pixe1 9", "Pіxel 9"].enumerated() {
            var fake = Phone(nodeKey: "nodekey:fake-\(i)")
            fake.name = name
            let end = try rig.dial(fake, enroll: true)
            // Bounded: a refusal or a card, whichever comes (a card would wait for its answer).
            for _ in 0..<2000 where rig.net.refusals.count <= i && rig.shown.isEmpty && rig.asks.showing == nil {
                await drainMain()
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(rig.net.refusals.count == i + 1 && rig.shown.isEmpty, "\(name): refusals \(rig.net.refusals.map(\.line)) cards \(rig.shown.map(\.title))")
            guard rig.net.refusals.count == i + 1 else { return }
            #expect(await end.closed().contains("refused"), "\(name)")
        }
        #expect(rig.shown.isEmpty)
        #expect(rig.net.refusals.count == 2 && rig.net.refusals.allSatisfy { $0.why != nil })
        #expect(rig.net.refusals.first?.line == "Pixe1 9 can't join · its name looks like Pixel 9")
        // Hidden characters never reach a card here: the name is cleaned first (`MacNet.clean`),
        // so this reads "Pixel 9" exactly, a reinstall's name, and its card shows its own key.
        var hidden = Phone(nodeKey: "nodekey:fake-2")
        hidden.name = "Pixel\u{202E} 9"
        let end = try rig.dial(hidden, enroll: true)
        #expect(await rig.cards.next() == "Pixel 9 wants to join")
        #expect(rig.shown.first?.key == hidden.key.publicKey)
        rig.asks.answer(false)
        #expect(await end.closed() == "bye refused")
    }
}

/// RC4 (LS1-4): names as an Allow card reads them.
@Suite("name check")
struct NameCheckTests {
    @Test func hiddenMixedAndLookalikeNamesAreRefusedTheSameNameIsnt() {
        #expect(NameCheck.refusal("Pixel 9", others: ["Pixel 9", "mybox"]) == nil)
        #expect(NameCheck.refusal("Pixel 8", others: ["Pixel 9"]) == nil)
        #expect(NameCheck.refusal("Pixe1 9", others: ["Pixel 9"]) == "its name looks like Pixel 9")
        #expect(NameCheck.refusal("PIXEL 9", others: ["Pixel 9"]) == "its name looks like Pixel 9")
        #expect(NameCheck.refusal("myb0x", others: ["mybox"]) == "its name looks like mybox")
        #expect(NameCheck.refusal("Pіxel", others: []) == "its name mixes alphabets")
        #expect(NameCheck.refusal("Pixel\u{200B} 9", others: []) == "its name has hidden characters")
        #expect(NameCheck.refusal("Pixel\u{202E} 9", others: []) == "its name has hidden characters")
        #expect(NameCheck.refusal("Галина", others: []) == nil)
    }

    /// The phone's Join screen prints the same digits (`KeyPrintTest` on Android: "abc").
    @Test func keyPrintsAreTheSHA256sFirstDigits() {
        #expect(KeyPrint.groups(Data("abc".utf8)) == "ba78 16bf 8f01" && KeyPrint.short(Data("abc".utf8)) == "ba7816bf")
    }
}
