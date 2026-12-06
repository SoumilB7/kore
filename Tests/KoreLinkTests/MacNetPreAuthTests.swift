import Foundation
import KoreNet
import KoreTrust
import Tailnet
import Testing

@testable import KoreLink

/// In `MacNetTests`' suite: its rigs share `NetAudit.watch`, so they run one at a time.
extension MacNetTests {
    /// The Mac's listener: a phone proven, or its own node too slow for the window, spends none
    /// of its address's three pre-auth connections a minute. A phone on mobile data reconnects
    /// at each network change; each proven link spent one, and the fourth in a minute was closed
    /// unread (mybox's side of it, 2026-12-06). A node the book doesn't hold still spends them.
    @Test func aKnownPhoneSpendsNoPreAuthSlot() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        let pixel = Phone()
        try rig.allow(pixel)
        for i in 0..<5 {
            // As the listener admits it.
            #expect(rig.net.limiter.admit(pixel.address), "link \(i + 1) turned away")
            let phone = try rig.dial(pixel)
            await phone.next("snapshot")
            phone.close("quit")
        }
        /// Takes the challenge, then sends its first byte after the window. Whether it was
        /// admitted, as the listener would.
        func slow(_ address: String, key: String) async throws -> Bool {
            guard rig.net.limiter.admit(address) else { return false }
            let (raw, mac) = try Sockets.pair()
            defer { Sockets.closeFD(raw) }
            Sockets.setNonBlocking(raw)
            rig.net.greet(mac, remote: address, whois: StubTailnet.who(key: key))
            var challenged = false, ended = false
            let end = ContinuousClock.now + .seconds(5)
            while !ended, ContinuousClock.now < end {
                await Task.yield()
                do {
                    let bytes = try Sockets.read(raw, max: 4096)
                    if bytes.isEmpty { ended = true } else if !challenged {
                        challenged = true
                        rig.clock.advance(NetSession.preAuthWindow + 1)
                        try Sockets.writeAll(raw, Data([0]))
                    }
                } catch SocketError.timedOut {
                    continue
                } catch {
                    ended = true
                }
            }
            #expect(challenged && ended)
            while rig.net.handshaking > 0, ContinuousClock.now < end { await Task.yield() }
            return true
        }
        for i in 0..<4 { #expect(try await slow(pixel.address, key: pixel.nodeKey), "slow \(i + 1) turned away") }
        var admitted = 0
        for _ in 0..<4 { if try await slow("100.64.0.77", key: "nodekey:stranger") { admitted += 1 } }
        #expect(admitted == 3)
    }
}
