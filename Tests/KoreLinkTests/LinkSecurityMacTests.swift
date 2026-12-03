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
