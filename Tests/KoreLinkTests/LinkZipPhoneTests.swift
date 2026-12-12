import Foundation
import KoreNet
import KoreTrust
@testable import LinkProtocol
import Testing

@testable import KoreLink
@testable import src

extension MacNetTests {
    @Test func aPhoneWhoseHelloSaysItGetsTheWelcomeOnDeflated() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        for _ in 0..<30 { _ = try rig.source.add(Bool.random() ? "claude" : "codex") }
        let pixel = Phone()
        try rig.allow(pixel)

        let before = try rig.dial(pixel)
        await before.next("attn.state")
        #expect(before.packedTypes.isEmpty && before.types.prefix(2) == ["welcome", "snapshot"])
        before.close("quit")
        _ = await before.closed()

        for _ in 0..<2 {
            let phone = try rig.dial(pixel, linkCaps: [LinkZip.cap])
            await phone.next("attn.state")
            #expect(phone.packedTypes.contains("snapshot") && phone.types.prefix(2) == ["welcome", "snapshot"])
            phone.close("quit")
            _ = await phone.closed()
        }
    }
}
