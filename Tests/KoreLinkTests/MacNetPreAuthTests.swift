import Foundation
import KoreNet
import KoreTrust
import Tailnet
import Testing

@testable import KoreLink

/// In `MacNetTests`' suite: its rigs share `NetAudit.watch`, so they run one at a time.
extension MacNetTests {
    /// Takes the challenge on a fresh connection from `address` as node `key`, then sends its
    /// first byte after the window. Whether it was admitted, as the listener would.
    private func slow(_ rig: MacRig, _ address: String, key: String) async throws -> Bool {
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

    /// Whether the Mac sent `fd` its challenge (else closed it unread).
    private func challenged(_ fd: Int32) async -> Bool {
        Sockets.setNonBlocking(fd)
        let end = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < end {
            await Task.yield()
            do {
                return !(try Sockets.read(fd, max: 4096)).isEmpty
            } catch SocketError.timedOut {
                continue
            } catch {
                return false
            }
        }
        return false
    }

    /// The Mac's listener: a phone proven spends none of its address's three pre-auth
    /// connections a minute (a phone on mobile data reconnects at each network change), and its
    /// own node too slow for the window gets that back once a minute: three slow tries, then it
    /// gets in. Once only: a fourth timeout spends its slot. A node the book doesn't hold gets
    /// nothing back.
    @Test func aSlowPhoneGetsInWithinItsMinute() async throws {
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
        for i in 0..<3 { #expect(try await slow(rig, pixel.address, key: pixel.nodeKey), "slow \(i + 1) turned away") }
        #expect(rig.net.limiter.admit(pixel.address), "the phone turned away after three slow tries")
        let phone = try rig.dial(pixel)
        await phone.next("snapshot")
        phone.close("quit")
        #expect(try await slow(rig, pixel.address, key: pixel.nodeKey), "its third slot")
        #expect(try await slow(rig, pixel.address, key: pixel.nodeKey) == false, "a timeout given back twice in a minute")
        var admitted = 0
        for _ in 0..<4 { if try await slow(rig, "100.64.0.77", key: "nodekey:stranger") { admitted += 1 } }
        #expect(admitted == 3)
    }

    /// A paused phone gets nothing back: its timeouts spend its three.
    @Test func aPausedPhoneGetsNothingBack() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        let pixel = Phone()
        try rig.allow(pixel, paused: true)
        var admitted = 0
        for _ in 0..<4 { if try await slow(rig, pixel.address, key: pixel.nodeKey) { admitted += 1 } }
        #expect(admitted == 3)
    }

    /// One phone the book holds (stolen, not yet removed) holds at most two handshakes open at
    /// once, from an address or its node: it can't fill the Mac's sixteen, and every other device
    /// gets in (Edge Cases NG-1, 2026-12-06).
    @Test func oneKnownPhoneCantHoldEveryHandshake() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        let pixel = Phone()
        let other = Phone(name: "Pixel 8", nodeKey: "nodekey:pixel8", address: "100.64.0.10")
        try rig.allow(pixel)
        try rig.allow(other)
        var silent: [Int32] = []
        defer { for fd in silent { Sockets.closeFD(fd) } }
        /// A connection from `address` as `pixel`'s node that never speaks: whether it was challenged.
        func hold(_ address: String) async throws -> Bool {
            let (raw, mac) = try Sockets.pair()
            silent.append(raw)
            rig.net.greet(mac, remote: address, whois: StubTailnet.who(key: pixel.nodeKey))
            return await challenged(raw)
        }
        var held = 0
        for _ in 0..<4 { if try await hold(pixel.address) { held += 1 } }
        #expect(held == PreAuthLimiter.atOnce)
        #expect(rig.net.handshaking == PreAuthLimiter.atOnce)
        // Its node from its other address: held to the same two.
        #expect(try await hold("fd7a:115c:a1e0::9") == false)
        // Another phone, while those two are held: in.
        let phone = try rig.dial(other)
        await phone.next("snapshot")
        phone.close("quit")
    }
}
