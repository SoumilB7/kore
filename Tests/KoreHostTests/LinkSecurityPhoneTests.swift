import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol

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
        #expect(!rig.store.claimed)
    }

    @Test func aPhoneKeepsItsAccessWhileItsMacIsAway() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac"), phone = Device("pixel", kind: .phone)
        try rig.allow(mac)
        let raiseKey = SoftwareIdentity()
        let mine = phoneRecord(rig, phone, raise: raiseKey, issuedBy: mac.id)
        try rig.store.book.update { $0.append(mine) }
        func caps(_ welcome: Object) -> [String] { welcome["caps"] as? [String] ?? [] }
        let owner = try rig.dial(mac)
        try await owner.until { owner.up || owner.closed != nil }
        try owner.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "v1", rev: 3, records: [mine], merge: true)))
        try await owner.until { owner.decoded(DevicesWire.Result.self).count == 1 }
        owner.session.close("away")
        for _ in 0..<10 { rig.clock.advance(86_400) }
        let d = try dial(rig, phone)
        let welcome = try await within("in, in full") { [d] in try await d.next("welcome") }
        #expect(!caps(welcome).contains(DeviceBook.staleCap) && caps(welcome).contains("history") && caps(welcome).contains(Reallow.cap), "\(caps(welcome))")
        try await within("its snapshot") { [d] in try await d.next("snapshot") }
        d.send(#"{"t":"cmd","id":"s1","cmd":{"type":"folder.add","path":"/nonexistent/x"}}"#)
        let sent = try await within("a change taken up") { [d] in try await d.next("result", id: "s1") }
        #expect(sent["code"] as? String != ResultCode.deniedControl.rawValue, "\(sent.fields)")
        guard case .device = try rig.store.remove(DeviceRecord.code(phone.id)) else { Issue.record("not removed"); return }
        rig.rig.host.devicesChanged()
        let why = try await within("ended") { [d] in try await d.closed() }
        #expect(why.contains("revoked"), "\(why)")
    }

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
