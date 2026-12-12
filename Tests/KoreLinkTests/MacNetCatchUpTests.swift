import Foundation
import HostClient
import KoreTrust
import Testing

@testable import KoreLink
@testable import KoreNet

@MainActor
final class FakeBoxLink: BoxDevicesLink {
    var boxPeer: NetPeer?
    var takesMerge = true
    var takesVouch = false
    var dialNumber = 1
    var takesReallow = false
    var posted: [DevicesWire.Set] = []
    var reallows: [Reallow.Ask] = []

    init(box: DeviceRecord?, rev: Int?) {
        boxPeer = box.map { NetPeer(record: $0, abilities: [.read, .ask, .run], service: "link", resumed: false, ticket: Data(), devicesRev: rev) }
    }

    func post(_ payload: Data) -> Bool {
        if let ask = DevicesWire.decode(Reallow.Ask.self, payload), ask.t == Reallow.ask {
            reallows.append(ask)
        } else if let set = DevicesWire.decode(DevicesWire.Set.self, payload) {
            posted.append(set)
        }
        return true
    }
}

@Suite("mac net catch-up", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct MacNetCatchUpTests {
    func rig(tailnetBox: Bool = false) throws -> (MacRig, DeviceRecord) {
        let rig = try MacRig()
        rig.net.pushDevices = nil
        let box = DeviceRecord(
            id: UUID(), name: "mybox", kind: .box, abilities: [.read, .ask, .run], identityKey: SoftwareIdentity().publicKey,
            nodeKeys: tailnetBox ? ["ssh", "nodekey:box"] : ["ssh"], userId: tailnetBox ? 7 : nil, fqdn: tailnetBox ? "mybox.tail.ts.net." : "",
            added: Date())
        try rig.host.book.update { $0.append(box) }
        rig.host.directory.upsert(.init(device: box.id, name: "mybox", ssh: "mybox", nodeKey: nil, identityKey: box.identityKey, enrolled: true))
        return (rig, box)
    }

    func ok(_ link: FakeBoxLink, rev: Int, _ rig: MacRig) {
        rig.net.took(DevicesWire.Result(id: link.posted.last!.id, ok: true, rev: rev))
    }

    @Test func anEarlierHoldsTimerNeverEndsANewerHold() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        rig.host.directory.update { $0[box.id.uuidString.lowercased()]?.on = true }
        var holds: [String] = []
        rig.net.reachBox = { _ in
            holds.append("held")
            return { holds.append("released") }
        }
        rig.net.boxLinks = { [] }
        try rig.allow(Phone())
        rig.net.phonesChanged()
        #expect(holds == ["held"])
        let link = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(link)
        ok(link, rev: 3, rig)
        #expect(holds == ["held", "released"])
        rig.timers.advance(20)
        try rig.allow(Phone(nodeKey: "nodekey:p2"))
        rig.net.phonesChanged()
        rig.timers.advance(10)
        #expect(holds == ["held", "released", "held"], "the first hold's timer let go of the second")
        rig.timers.advance(20)
        #expect(holds == ["held", "released", "held", "released"])
    }

    @Test func aBoxThatLinksAfterThePhoneWasAllowedGetsItsRecord() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        let pixel = Phone()
        try rig.allow(pixel)
        let link = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(link)
        let set = try #require(link.posted.first)
        #expect(link.posted.count == 1 && set.merge == true && set.records.map(\.id) == [pixel.id])
    }

    @Test func pausedPhonesGoToo() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        let pixel = Phone()
        try rig.allow(pixel, paused: true)
        let link = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(link)
        #expect(link.posted.first?.records.first?.isPaused == true)
    }

    @Test func aBoxThatTookThePushIsNotPushedAgain() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        try rig.allow(Phone())
        let first = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(first)
        ok(first, rev: 3, rig)
        let again = FakeBoxLink(box: box, rev: 3)
        rig.net.catchUp(again)
        #expect(again.posted.isEmpty)
    }

    @Test func aBoxWithANewerRevIsNotPushed() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        try rig.allow(Phone())
        let first = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(first)
        ok(first, rev: 3, rig)
        let newer = FakeBoxLink(box: box, rev: 7)
        rig.net.catchUp(newer)
        #expect(newer.posted.isEmpty)
    }

    @Test func aBoxWhoseBookFellBehindIsPushedAgain() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        try rig.allow(Phone())
        let first = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(first)
        ok(first, rev: 3, rig)
        let restored = FakeBoxLink(box: box, rev: 1)
        rig.net.catchUp(restored)
        #expect(restored.posted.count == 1)
    }

    @Test func aRemoveWhileTheBoxWasOfflineReachesItOnReconnect() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        let pixel = Phone()
        try rig.allow(pixel)
        let first = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(first)
        ok(first, rev: 3, rig)
        try rig.host.book.remove(pixel.id)
        let back = FakeBoxLink(box: box, rev: 3)
        rig.net.catchUp(back)
        let set = try #require(back.posted.first)
        #expect(set.merge == true && set.records.isEmpty)
    }

    @Test func aRefusedPushIsSentAgainAtTheNextLinkUp() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        try rig.allow(Phone())
        let first = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(first)
        rig.net.took(DevicesWire.Result(id: first.posted[0].id, ok: false, rev: 2, message: "devices.set from a non-owner"))
        #expect(rig.host.directory.all[box.id.uuidString.lowercased()]?.pushed == nil)
        let next = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(next)
        #expect(next.posted.count == 1)
    }

    @Test func oneLinkUpTwiceSendsOnePush() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        try rig.allow(Phone())
        let link = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(link)
        rig.net.catchUp(link)
        #expect(link.posted.count == 1)
    }

    @Test func aLinkThatDropsBeforeTheAnswerIsPushedAgainOnItsNextDial() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        try rig.allow(Phone())
        let link = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(link)
        link.dialNumber = 2
        rig.net.catchUp(link)
        #expect(link.posted.count == 2)
    }

    @Test func withNoPhoneAndNoPortTheIdentityIsStillReadAndABoxIsToldNone() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        let net = MacNet(host: rig.host, feed: rig.feed, asks: rig.asks, clock: rig.clock.function)
        net.background = { $0() }
        net.foreground = { work in MainActor.assumeIsolated { work() } }
        let link = FakeBoxLink(box: box, rev: 3)
        net.boxLinks = { [link] }
        defer { net.stop() }
        net.refresh()
        #expect(!net.listening && net.device == rig.host.device)
        let set = try #require(link.posted.first)
        #expect(set.merge == true && set.records.isEmpty)
    }

    @Test func aPlainSSHGrantLinkIsNeverPushed() throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        try rig.allow(Phone())
        let grant = FakeBoxLink(box: nil, rev: nil)
        rig.net.catchUp(grant)
        let old = FakeBoxLink(box: nil, rev: nil)
        old.takesMerge = false
        rig.net.catchUp(old)
        #expect(grant.posted.isEmpty && old.posted.isEmpty)
    }

    @Test func aChangeOnTheMacReachesEveryLinkedBox() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        let link = FakeBoxLink(box: box, rev: 2)
        rig.net.boxLinks = { [link] }
        let pixel = Phone()
        try rig.allow(pixel)
        rig.net.phonesChanged()
        #expect(link.posted.map { $0.records.map(\.id) } == [[pixel.id]])
    }

    @Test func aBoxHearsTheNameTheOwnerGaveItHere() throws {
        let (rig, box) = try rig()
        defer { rig.finish() }
        let link = FakeBoxLink(box: box, rev: 2)
        rig.net.boxLinks = { [link] }
        rig.net.catchUp(link)
        #expect(link.posted.map(\.name) == ["mybox"])
        ok(link, rev: 2, rig)
        try rig.host.book.update { devices in for i in devices.indices where devices[i].id == box.id { devices[i].name = "build box" } }
        rig.net.catchUpBoxes()
        #expect(link.posted.map(\.name) == ["mybox", "build box"])
        #expect(DevicesWire.decode(DevicesWire.Set.self, DevicesWire.encode(DevicesWire.Set(id: "x", rev: 0, records: [])))?.name == nil)
    }

    @Test func whatABoxOwesTruthTable() {
        let me = UUID()
        let took = NodeDirectory.Pushed(by: me, bookRev: 5, boxRev: 3)
        #expect(MacNet.owes(nil, by: me, bookRev: 5, boxRev: 3))
        #expect(!MacNet.owes(took, by: me, bookRev: 5, boxRev: 3))
        #expect(!MacNet.owes(took, by: me, bookRev: 5, boxRev: 4))
        #expect(MacNet.owes(took, by: me, bookRev: 5, boxRev: 2))
        #expect(MacNet.owes(took, by: me, bookRev: 6, boxRev: 3))
        #expect(MacNet.owes(took, by: UUID(), bookRev: 5, boxRev: 3))
        #expect(MacNet.owes(took, by: me, bookRev: 5, boxRev: nil))
    }

    @Test func aBoxThatTookThePhoneTellsLinkedPhonesTheDirectory() async throws {
        let (rig, box) = try rig(tailnetBox: true)
        defer { rig.finish() }
        let pixel = Phone()
        try rig.allow(pixel)
        let phone = try rig.dial(pixel)
        await phone.next("attn.state")
        let link = FakeBoxLink(box: box, rev: 2)
        rig.net.catchUp(link)
        ok(link, rev: 3, rig)
        let set = await phone.next("devices.set")
        #expect((set["records"] as? [[String: Any]])?.compactMap { $0["id"] as? String }.map { $0.lowercased() } == [
            rig.host.device.uuidString.lowercased(), box.id.uuidString.lowercased(),
        ])
    }

    @Test func thePhonesHoldTheBusWhileAPhoneIsAllowed() throws {
        let rig = try MacRig()
        defer { rig.finish() }
        rig.net.refresh()
        #expect(rig.host.holds[MacNet.busKey] == false)
        try rig.allow(Phone())
        rig.net.refresh()
        #expect(rig.host.holds[MacNet.busKey] == true)
        rig.net.stop()
        #expect(rig.host.holds[MacNet.busKey] == false)
    }
}
