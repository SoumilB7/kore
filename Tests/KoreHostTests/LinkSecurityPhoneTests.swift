import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol

/// Link security (0.3.12) RC3 with a live phone end: a box no owner Mac vouched for lately
/// refuses phones, and an owner's phone removes a lost Mac with its fingerprint.
extension NetPhoneHostTests {
    func signedRaise(_ d: LiveEnd, id: String, chatId: String, modeId: String, key: SoftwareIdentity) async throws -> Object {
        d.send(#"{"t":"raise.chal","id":"c-\#(id)","chatId":"\#(chatId)","modeId":"\#(modeId)"}"#)
        let reply = try await d.next("raise.chal", id: "c-" + id)
        let text = try #require(reply["nonce"] as? String)
        let nonce = try #require(Data(base64Encoded: text))
        let sig = try key.sign(RaiseCheck.digest(binding: try #require(d.binding), nonce: nonce, chatId: chatId, modeId: modeId))
        d.send(#"{"t":"cmd","id":"\#(id)","cmd":{"type":"raise","chatId":"\#(chatId)","modeId":"\#(modeId)","nonce":"\#(text)","sig":"\#(sig.base64EncodedString())"}}"#)
        return try await d.next("result", id: id)
    }

    /// RC3 (LS4-3): the owner's phone removes a lost Mac at a box, its fingerprint checked: the
    /// Mac and the phones it allowed go, the phone asking stays; a wrong fingerprint removes nothing.
    @Test func anOwnersPhoneRemovesALostMacWithItsFingerprint() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let lost = Device("mac"), phone = Device("pixel", kind: .phone), other = Device("tablet", kind: .phone)
        try rig.allow(lost)
        let raiseKey = SoftwareIdentity()
        let mine = phoneRecord(rig, phone, raise: raiseKey, issuedBy: lost.id)
        let theirs = rig.record(other, issuedBy: lost.id)
        try rig.store.book.update { $0 += [mine, theirs] }
        let d = try dial(rig, phone)
        try await d.next("attn.state")
        let mac = lost.id.uuidString.lowercased()
        let wrong = try await signedRaise(d, id: "r1", chatId: mac, modeId: LinkRaiseWire.revokeMac, key: SoftwareIdentity())
        let kept = try rig.store.book.record(lost.id)
        #expect(wrong["ok"] as? Bool == false && kept != nil)
        let ok = try await signedRaise(d, id: "r2", chatId: mac, modeId: LinkRaiseWire.revokeMac, key: raiseKey)
        #expect(ok["ok"] as? Bool == true)
        #expect(try rig.store.book.record(lost.id) == nil && rig.store.book.record(other.id) == nil)
        #expect(try rig.store.book.record(phone.id) != nil)
        #expect(journal.audit("revoke").contains { $0.contains(mac) && $0.contains("how=phone") })
        // No owner Mac is left: `kore-host join` claims the box again.
        #expect(!rig.store.claimed)
    }

    /// RC3: a box whose owner Macs last vouched for its book over `vouchFor` ago refuses phones
    /// (`bye stale`) until one vouches again; a box no Mac has vouched for (an older Mac's) never does.
    @Test func aBoxNoMacVouchedForLatelyRefusesPhones() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac"), phone = Device("pixel", kind: .phone)
        try rig.allow(mac)
        try rig.store.book.update { $0.append(rig.record(phone, issuedBy: mac.id)) }
        let mine = rig.record(phone, issuedBy: mac.id)
        // Never vouched: phones come in.
        rig.clock.advance(DeviceBook.vouchFor * 2)
        var d = try dial(rig, phone)
        try await within("in, never vouched") { [d] in try await d.next("attn.state") }
        d.close("done")
        // The owner Mac vouches (a merge from 0.3.12 carries its rev), then is quiet for longer
        // than `vouchFor`: refused.
        let owner = try rig.dial(mac)
        try await owner.until { owner.up || owner.closed != nil }
        try owner.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "v1", rev: 3, records: [mine], merge: true)))
        try await owner.until { owner.decoded(DevicesWire.Result.self).count == 1 }
        let first = owner.decoded(DevicesWire.Result.self)[0]
        #expect(first.ok, "\(first.message ?? "")")
        rig.clock.advance(DeviceBook.vouchFor + 60)
        #expect(rig.store.stale(at: rig.clock.now), "vouches \(rig.store.book.vouches()) owners \((try? rig.store.book.read().devices.filter(\.owner).map(\.name)) ?? [])")
        d = try dial(rig, phone)
        let why = try await within("refused as stale") { [d] in try await d.closed() }
        #expect(why.contains("stale"), "\(why)")
        // It vouches again (the same rev): back in.
        try owner.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "v2", rev: 3, records: [mine], merge: true)))
        try await owner.until { owner.decoded(DevicesWire.Result.self).count == 2 }
        let merged = owner.decoded(DevicesWire.Result.self).map(\.ok)
        #expect(!merged.contains(false))
        d = try dial(rig, phone)
        try await within("in, vouched again") { [d] in try await d.next("attn.state") }
    }

    /// A wait that says which step never came, in place of a test that hangs.
    @discardableResult
    func within<T: Sendable>(_ what: String, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let value = first else {
                Issue.record("never came: \(what)")
                throw CancellationError()
            }
            return value
        }
    }
}
