import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14, S1's rest (M2): a phone's fingerprint raise names no version on the wire, so the box
/// binds the tier's version into the challenge it hands out and checks it when the raise lands.
extension NetPhoneHostTests {
    /// The challenge, and the signed raise sent once `meanwhile` has run.
    func boundRaise(
        _ d: LiveEnd, id: String, chatId: String, modeId: String, key: SoftwareIdentity, meanwhile: () -> Void = {}
    ) async throws -> Object {
        d.send(#"{"t":"raise.chal","id":"c-\#(id)","chatId":"\#(chatId)","modeId":"\#(modeId)"}"#)
        let reply = try await d.next("raise.chal", id: "c-" + id)
        let text = try #require(reply["nonce"] as? String)
        let nonce = try #require(Data(base64Encoded: text))
        meanwhile()
        let sig = try key.sign(RaiseCheck.digest(binding: try #require(d.binding), nonce: nonce, chatId: chatId, modeId: modeId))
        d.send(#"{"t":"cmd","id":"\#(id)","cmd":{"type":"raise","chatId":"\#(chatId)","modeId":"\#(modeId)","nonce":"\#(text)","sig":"\#(sig.base64EncodedString())"}}"#)
        return try await d.next("result", id: id)
    }

    /// A chat a Mac has named a version for takes the phone's raise on the version its challenge
    /// saw; one the box lowered between the challenge and the fingerprint refuses it.
    @Test func aPhonesTierRaiseIsBoundToItsChallenge() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let host = rig.rig.host
        let phone = Device("pixel", kind: .phone)
        let raiseKey = SoftwareIdentity()
        let made = phoneRecord(rig, phone, raise: raiseKey)
        try rig.store.book.update { $0.append(made) }
        let hc = try #require(host.newChat(folder: rig.rig.folder.path, provider: "claude", modelId: nil))
        #expect(host.tierSaid("watch", until: nil, rev: hc.record.arsenalRev ?? 0, hc) == nil && hc.versioned == true)
        let d = try dial(rig, phone)
        try await d.next("attn.state")

        let ok = try await boundRaise(d, id: "r1", chatId: hc.id, modeId: "arsenal.own", key: raiseKey)
        #expect(ok["ok"] as? Bool == true && hc.arsenal == "own", "\(ok.fields)")

        // Lowered on the box after the challenge went: the fingerprint's raise is refused.
        let late = try await boundRaise(d, id: "r2", chatId: hc.id, modeId: "arsenal.drive", key: raiseKey) {
            host.arsenalSaid("watch", hc)
        }
        #expect(late["ok"] as? Bool == false && late["code"] as? String == "conflict" && hc.arsenal == "watch", "\(late.fields)")
    }
}
