import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol

/// Link security (0.3.12) RC3 with a live phone end: a box no owner Mac vouched for lately
/// lets phones only read, and an owner's phone removes a lost Mac with its fingerprint.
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

    /// RC3 + N3-1: a box whose owner Macs last vouched for its book over `vouchFor` ago lets
    /// phones read only, and says so (the welcome's `stale` cap); what they'd change is refused
    /// with one plain line, but removing a lost Mac still goes through. A vouch, or the time
    /// running out, mid-link ends it with `stale`, and the phone dials back to the other welcome.
    /// A box no Mac has vouched for (an older Mac's) never limits phones.
    @Test func aBoxNoMacVouchedForLatelyLetsPhonesOnlyRead() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac"), phone = Device("pixel", kind: .phone)
        try rig.allow(mac)
        let raiseKey = SoftwareIdentity()
        let mine = phoneRecord(rig, phone, raise: raiseKey, issuedBy: mac.id)
        try rig.store.book.update { $0.append(mine) }
        func caps(_ welcome: Object) -> [String] { welcome["caps"] as? [String] ?? [] }
        // Never vouched: in, in full.
        rig.clock.advance(DeviceBook.vouchFor * 2)
        var d = try dial(rig, phone)
        let open = try await within("in, never vouched") { [d] in try await d.next("welcome") }
        #expect(!caps(open).contains(DeviceBook.staleCap) && caps(open).contains("history"))
        d.close("done")
        // The owner Mac vouches (a merge from 0.3.12 carries its rev), then is quiet for longer
        // than `vouchFor`: read only.
        let owner = try rig.dial(mac)
        try await owner.until { owner.up || owner.closed != nil }
        try owner.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "v1", rev: 3, records: [mine], merge: true)))
        try await owner.until { owner.decoded(DevicesWire.Result.self).count == 1 }
        let first = owner.decoded(DevicesWire.Result.self)[0]
        #expect(first.ok, "\(first.message ?? "")")
        rig.clock.advance(DeviceBook.vouchFor + 60)
        #expect(rig.store.stale(at: rig.clock.now), "vouches \(rig.store.book.vouches())")
        d = try dial(rig, phone)
        let limited = try await within("in, read only") { [d] in try await d.next("welcome") }
        #expect(caps(limited).contains(DeviceBook.staleCap) && !caps(limited).contains("history"), "\(caps(limited))")
        try await within("its snapshot") { [d] in try await d.next("snapshot") }
        d.send(#"{"t":"cmd","id":"s1","cmd":{"type":"folder.add","path":"/tmp/x"}}"#)
        let sent = try await within("a change refused") { [d] in try await d.next("result", id: "s1") }
        #expect(sent["ok"] as? Bool == false && sent["message"] as? String == LinkClient.staleLine, "\(sent.fields)")
        let mode = try await within("a mode raise refused") { [d] in try await self.signedRaise(d, id: "r1", chatId: "c-1", modeId: "auto", key: raiseKey) }
        #expect(mode["ok"] as? Bool == false && mode["message"] as? String == LinkClient.staleLine, "\(mode.fields)")
        // It vouches again (the same rev): the read-only link ends, and the next is in full.
        try owner.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "v2", rev: 3, records: [mine], merge: true)))
        try await owner.until { owner.decoded(DevicesWire.Result.self).count == 2 }
        #expect(!owner.decoded(DevicesWire.Result.self).map(\.ok).contains(false))
        d.send(#"{"t":"cmd","id":"s2","cmd":{"type":"folder.add","path":"/tmp/x"}}"#)
        let why = try await within("ended as stale") { [d] in try await d.closed() }
        #expect(why.contains("stale"), "\(why)")
        d = try dial(rig, phone)
        let back = try await within("in, vouched again") { [d] in try await d.next("welcome") }
        #expect(!caps(back).contains(DeviceBook.staleCap))
        d.close("done")
        // Stale again (the Mac is lost): the phone still removes it there.
        rig.clock.advance(DeviceBook.vouchFor + 60)
        d = try dial(rig, phone)
        try await within("in, read only again") { [d] in try await d.next("snapshot") }
        let gone = try await within("the lost Mac removed") { [d] in
            try await self.signedRaise(d, id: "r2", chatId: mac.id.uuidString.lowercased(), modeId: LinkRaiseWire.revokeMac, key: raiseKey)
        }
        #expect(gone["ok"] as? Bool == true, "\(gone.fields)")
        #expect(try rig.store.book.record(mac.id) == nil && rig.store.book.record(phone.id) != nil)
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
