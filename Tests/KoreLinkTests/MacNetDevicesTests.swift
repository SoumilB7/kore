import Foundation
import HostClient
import KoreNet
import KoreTrust
@testable import LinkProtocol
import Tailnet
import Testing

@testable import KoreLink
@testable import KoreUI

extension MacNetTests {
    @Test func devicesReadALinkedPhoneAndItsMoreMenu() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        let devices = MacNetDevices { rig.net }
        let pixel = Phone()
        try rig.allow(pixel)
        #expect(devices.phones.map(\.connected) == [false])
        let phone = try rig.dial(pixel)
        await phone.next("attn.state")
        phone.send(#"{"t":"presence","onScreen":true,"chatId":"c-1"}"#)
        phone.send(#"{"t":"cmd","id":"after","cmd":{"type":"chat.stop","chatId":"no-such"}}"#)
        _ = await phone.next("result", id: "after")
        #expect(rig.net.phones[pixel.id]?.client.watching == "c-1")
        let row = try #require(devices.phones.first)
        #expect(row.connected && row.name == "Pixel 9" && !row.paused && row.nodeKeys == ["nodekey:pixel"])
        devices.rename(pixel.id, to: "  Pixel 9 Pro ")
        #expect(try rig.host.book.record(pixel.id)?.name == "Pixel 9 Pro" && rig.pushed.last?.first?.name == "Pixel 9 Pro")
        devices.setPaused(pixel.id, true)
        await phone.next("paused")
        #expect(try rig.host.book.record(pixel.id)?.isPaused == true && rig.pushed.last?.first?.isPaused == true)
        #expect(devices.phones.first.map { $0.paused && !$0.connected } == true)
        devices.setPaused(pixel.id, false)
        #expect(await phone.closed() == "bye online")
        #expect(try rig.host.book.record(pixel.id)?.isPaused == false)
        let back = try rig.dial(pixel)
        await back.next("snapshot")
        #expect(devices.phones.first?.connected == true)
        devices.remove(pixel.id)
        #expect(try rig.host.book.record(pixel.id) == nil && rig.pushed.last?.isEmpty == true && devices.phones.isEmpty)
    }

    @Test func devicesShowTheAddWindowAndItsOneRefusalLine() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        let devices = MacNetDevices { rig.net }
        #expect(devices.addUntil == nil)
        devices.openAddWindow()
        #expect(devices.addUntil != nil)
        let tagged = try rig.dial(Phone(nodeKey: "nodekey:ci"), whois: StubTailnet.who(key: "nodekey:ci", name: "ci-runner.tail.ts.net.", tags: ["tag:ci"]), enroll: true)
        #expect(await tagged.closed() == "bye unknown")
        #expect(devices.refusals == [DeviceRefusal(name: "ci-runner", tag: "tag:ci")])
        devices.closeAddWindow()
        #expect(devices.addUntil == nil && devices.refusals.isEmpty)
        let again = try rig.dial(Phone(nodeKey: "nodekey:ci2"), whois: StubTailnet.who(key: "nodekey:ci2", name: "ci-2.tail.ts.net.", tags: ["tag:ci"]), enroll: true)
        #expect(await again.closed() == "bye unknown")
        #expect(devices.refusals.isEmpty)
    }

    @Test func devicesAllowADeviceWaitingAtABox() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        let devices = MacNetDevices { rig.net }
        let key = SoftwareIdentity()
        let waiting = PendingDevice(
            nodeKey: "nodekey:p8", device: UUID(), name: "Pixel 8", kind: .phone, identityKey: key.publicKey, userId: 7, tags: [], fqdn: "pixel-8.tail.ts.net.",
            login: "me@example.com", at: Date())
        devices.ask(PendingRow(device: waiting, box: "mybox", at: "mybox"))
        #expect(await rig.cards.next() == "Pixel 8 wants to join")
        let card = try #require(rig.shown.last)
        #expect(card.node == "pixel-8" && card.login == "me@example.com" && card.kind == .phone)
        rig.asks.answer(true)
        let waitingID = try #require(waiting.device)
        let record = try #require(try rig.host.book.record(waitingID))
        #expect(record.kind == .phone && record.abilities == [.read, .ask] && record.issuedBy == rig.host.device && record.nodeKeys == ["nodekey:p8"])
        #expect(rig.pushed.last?.map(\.id) == [record.id])
        let box = PendingDevice(
            nodeKey: "nodekey:b4", device: UUID(), name: "box-4", kind: .box, identityKey: SoftwareIdentity().publicKey, userId: 7, tags: [], fqdn: "box-4.tail.ts.net.",
            login: "me@example.com", at: Date())
        devices.ask(PendingRow(device: box, box: "mybox", at: "mybox"))
        await rig.cards.next()
        #expect(rig.shown.last?.code != nil && rig.shown.last?.kind == .box)
        rig.asks.answer(false)
        let boxID = try #require(box.device)
        #expect(try rig.host.book.record(boxID) == nil)
    }
}

extension MacNetTests {
    @Test func aLinkedPhonesLogsComeInPiecesAndAreKept() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        let devices = MacNetDevices { rig.net }
        let pixel = Phone()
        try rig.allow(pixel)
        let phone = try rig.dial(pixel)
        await phone.next("attn.state")
        let log = "2026-11-17T10:41:03.118Z info screen on=true\n2026-11-17T10:41:04.000Z info node node=7f3a91c2 state=up\n"
        let half = log.utf16.count / 2
        let fetch = Task { @MainActor in await rig.net.phones[pixel.id]?.logs(wait: .seconds(5)) }
        let first = await phone.next("logs.get")
        #expect(first["offset"] as? Int == 0)
        let id = try #require(first.id)
        let a = String(log.prefix(half)).replacingOccurrences(of: "\n", with: "\\n")
        phone.send(#"{"t":"logs.chunk","id":"\#(id)","offset":0,"total":\#(log.utf16.count),"text":"\#(a)"}"#)
        let second = await phone.next("logs.get")
        #expect(second["offset"] as? Int == half)
        let b = String(log.dropFirst(half)).replacingOccurrences(of: "\n", with: "\\n")
        phone.send(#"{"t":"logs.chunk","id":"\#(id)","offset":\#(half),"total":\#(log.utf16.count),"text":"\#(b)"}"#)
        #expect(await fetch.value == log)
        #expect(await devices.fetchLogs(UUID(), name: "x") == nil)
    }
}
