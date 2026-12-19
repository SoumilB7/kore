import Foundation
import KoreNet
import KoreTrust
@testable import LinkProtocol
import Tailnet
import Testing

@testable import HostClient
@testable import KoreLink
@testable import KoreUI

extension MacNetTests {
    @Test func allowingANewPhoneRetiresOnlyThePhoneItsCardNamed() async throws {
        let first = Self.before(name: "Pixel 9"), second = Self.before(name: "Work phone", node: "nodekey:old2")
        let rig = try MacRig()
        defer { rig.finish() }
        rig.tailnet.set(Self.edgeStatus(peer: nil))
        try rig.host.book.update { $0 = [first, second] }
        rig.net.openAddWindow()
        let pixel = Phone()
        let phone = try rig.dial(pixel, whois: StubTailnet.who(key: pixel.nodeKey, name: "pixel.tail.ts.net."), enroll: true)
        await rig.cards.next()
        let card = try #require(rig.shown.first)
        rig.asks.answer(true)
        await phone.up()
        #expect(card.replaces?.hasPrefix("Replaces ") == true)
        let kept = try rig.host.book.read().devices.map(\.id)
        #expect(rig.audits("retire").count == 1)
        #expect(kept.contains(pixel.id) && kept.count == 2 && (kept.contains(first.id) != kept.contains(second.id)))
    }
}
