import Foundation
import KoreNet
import KoreTrust
import Synchronization
import Tailnet
import Testing

@testable import HostClient

@Suite("net claim", .serialized, .timeLimit(.minutes(1)))
struct NetClaimTests {
    struct Rig {
        let tailnet = FakeTailnet()
        let box: FakeNetBox
        let mac: NetClaim.Mac
        let root: URL

        init(window: Bool?, user: Int64 = 7) {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)", isDirectory: true)
            try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            box = FakeNetBox(root: root)
            box.claimWindow = window
            box.joinCode = "482913"
            tailnet.addBox()
            if user != 7 {
                let who = #"{"Node":{"Key":"nodekey:box","Name":"box-1.tail.ts.net."},"UserProfile":{"ID":\#(user),"LoginName":"them@example.com"}}"#
                tailnet.held.withLock { $0.whois["100.64.0.2"] = try! JSONDecoder().decode(TailnetWhoIs.self, from: Data(who.utf8)) }
            }
            let box = box
            tailnet.held.withLock { $0.dial = { _ in try box.accept(.tailnet) } }
            mac = NetClaim.Mac(
                tailnet: tailnet, device: UUID(), signer: SoftwareIdentity(), book: DeviceBook(url: root.appendingPathComponent("mac.json")), name: "MacBook")
        }

        func finish() { try? FileManager.default.removeItem(at: root) }

        func code(_ secret: String = "482913") -> String { ClaimCode.printed(secret: secret, key: box.identity.publicKey) }
    }

    @Test func learningNamesTheBoxAndItsKeyAndPinsNothing() throws {
        let rig = Rig(window: true)
        defer { rig.finish() }
        let claim = try NetClaim.learn(rig.mac, nodeKey: "nodekey:box", name: "box-1").get()
        #expect(claim.device == rig.box.device && claim.identityKey == rig.box.identity.publicKey)
        #expect(claim.nodeKey == "nodekey:box" && claim.address == "100.64.0.2" && claim.fqdn == "box-1.tail.ts.net.")
        #expect(try rig.mac.book.read().devices.isEmpty)
    }

    @Test func aClosedWindowSaysRunJoinAgain() {
        let rig = Rig(window: false)
        defer { rig.finish() }
        #expect(throws: ClaimFailure.notWaiting) { try NetClaim.learn(rig.mac, nodeKey: "nodekey:box", name: "box-1").get() }
        #expect(ClaimFailure.notWaiting.line == "waiting · run kore-host join again")
    }

    @Test func anotherUsersNodeIsNeverDialled() {
        let rig = Rig(window: true, user: 9)
        defer { rig.finish() }
        #expect(throws: ClaimFailure.notYours) { try NetClaim.learn(rig.mac, nodeKey: "nodekey:box", name: "box-1").get() }
    }

    @Test func allowPinsTheBoxAndMakesThisMacItsOwner() throws {
        let rig = Rig(window: true)
        defer { rig.finish() }
        let claim = try NetClaim.learn(rig.mac, nodeKey: "nodekey:box", name: "box-1").get()
        try NetClaim.finish(rig.mac, claim, code: rig.code()).get()
        let pinned = try #require(try rig.mac.book.record(rig.box.device))
        #expect(pinned.kind == .box && pinned.identityKey == rig.box.identity.publicKey && pinned.nodeKeys == ["nodekey:box"] && pinned.userId == 7)
        let owner = try #require(try rig.box.book.record(rig.mac.device))
        #expect(owner.owner && owner.kind == .mac)
    }

    @Test func aBoxThatAllowedThisMacIsLearnedAndPinned() throws {
        let rig = Rig(window: nil)
        defer { rig.finish() }
        try rig.box.allow(mac: rig.mac.device, key: rig.mac.signer.publicKey)
        let claim = try NetClaim.learn(rig.mac, nodeKey: "nodekey:box", name: "box-1").get()
        #expect(claim.device == rig.box.device && claim.identityKey == rig.box.identity.publicKey && claim.nodeKey == "nodekey:box")
        try NetClaim.finish(rig.mac, claim, code: rig.code()).get()
        let pinned = try #require(try rig.mac.book.record(rig.box.device))
        #expect(pinned.kind == .box && pinned.identityKey == rig.box.identity.publicKey)
    }

    @Test func aClaimThatDoesntTakeLeavesTheBookAsItWas() throws {
        let rig = Rig(window: true)
        defer { rig.finish() }
        let claim = try NetClaim.learn(rig.mac, nodeKey: "nodekey:box", name: "box-1").get()
        rig.box.claimWindow = false
        #expect(throws: ClaimFailure.notWaiting) { try NetClaim.finish(rig.mac, claim, code: rig.code()).get() }
        #expect(try rig.mac.book.read().devices.isEmpty)
    }

    @Test func aWrongClaimCodeClaimsNothing() throws {
        let rig = Rig(window: true)
        defer { rig.finish() }
        let claim = try NetClaim.learn(rig.mac, nodeKey: "nodekey:box", name: "box-1").get()
        #expect(throws: ClaimFailure.wrongCode) { try NetClaim.finish(rig.mac, claim, code: rig.code("000000")).get() }
        #expect(try rig.mac.book.read().devices.isEmpty && rig.box.book.read().devices.isEmpty)
        #expect(ClaimFailure.wrongCode.line == "the claim code didn't match · check kore-host join's and try again")
    }

    @Test func aCodeForAnotherKeyNeverLeavesTheMac() throws {
        let rig = Rig(window: true)
        defer { rig.finish() }
        let lookalike = try NetClaim.learn(rig.mac, nodeKey: "nodekey:box", name: "box-1").get()
        final class Dials: Sendable { let n = Mutex(0) }
        let dials = Dials()
        let box = rig.box
        rig.tailnet.held.withLock { $0.dial = { _ in dials.n.withLock { $0 += 1 }; return try box.accept(.tailnet) } }
        let real = SoftwareIdentity().publicKey
        let theirs = ClaimCode.printed(secret: "482913", key: real)
        #expect(throws: ClaimFailure.otherKey) { try NetClaim.finish(rig.mac, lookalike, code: theirs).get() }
        #expect(throws: ClaimFailure.otherKey) { try NetClaim.finish(rig.mac, lookalike, code: "482913").get() }
        #expect(dials.n.withLock { $0 } == 0)
        #expect(try rig.mac.book.read().devices.isEmpty && rig.box.book.read().devices.isEmpty)
        #expect(ClaimFailure.otherKey.line == "that code isn't for this key · check both against kore-host join")
    }

    @Test func aClaimCodeFitsOnlyItsKey() {
        let key = SoftwareIdentity().publicKey, other = SoftwareIdentity().publicKey
        let code = ClaimCode.printed(secret: "482913", key: key)
        #expect(code.count == 10 && code.hasPrefix("482913"))
        #expect(ClaimCode.secret(ClaimCode.shown(code), key: key) == "482913")
        #expect(ClaimCode.secret(code.prefix(3) + "-" + code.dropFirst(3), key: key) == "482913")
        #expect(ClaimCode.shown(code).split(separator: " ").map(\.count) == [3, 3, 4])
        let misses = (0..<200).filter { n in
            let secret = String(format: "%06d", n * 4_999)
            return ClaimCode.secret(ClaimCode.printed(secret: secret, key: key), key: other) == nil
        }.count
        #expect(misses >= 199)
        #expect(ClaimCode.secret("482913", key: key) == nil)
    }
}
