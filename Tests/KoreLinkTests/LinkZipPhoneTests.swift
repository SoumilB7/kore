import Foundation
import KoreNet
import KoreTrust
@testable import LinkProtocol
import Testing

@testable import KoreLink
@testable import src

/// Frame compression to a phone (0.3.14, the replica doc's §7b): the Mac's welcome and snapshot go
/// as soon as the session is up, so a phone says it reads deflated frames in its KoreNet hello
/// (`linkCaps`) and gets them from its first frame; one from before gets plain frames. In the
/// "mac net" suite: its rigs share `NetAudit.watch`.
extension MacNetTests {
    @Test func aPhoneWhoseHelloSaysItGetsTheWelcomeOnDeflated() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        for _ in 0..<30 { _ = try rig.source.add(Bool.random() ? "claude" : "codex") }
        let pixel = Phone()
        try rig.allow(pixel)

        // A phone from before: its hello says nothing, every frame plain.
        let before = try rig.dial(pixel)
        await before.next("attn.state")
        #expect(before.packedTypes.isEmpty && before.types.prefix(2) == ["welcome", "snapshot"])
        before.close("quit")
        _ = await before.closed()

        // Its first link and a redial: the snapshot deflated, read as it was.
        for _ in 0..<2 {
            let phone = try rig.dial(pixel, linkCaps: [LinkZip.cap])
            await phone.next("attn.state")
            #expect(phone.packedTypes.contains("snapshot") && phone.types.prefix(2) == ["welcome", "snapshot"])
            phone.close("quit")
            _ = await phone.closed()
        }
    }
}
