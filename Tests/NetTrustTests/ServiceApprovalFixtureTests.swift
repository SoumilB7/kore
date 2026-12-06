import Foundation
import KoreTrust
import Testing

/// `service.json` (made by an independent generator, the phone's key raise.json's): a service's
/// ask decodes, its approval signed `by` the answering device comes out byte for byte, and the
/// fixed fingerprint-key signature checks, as a box or a Mac checks a phone's Allow.
@Suite("service approval fixture")
struct ServiceApprovalFixtureTests {
    @Test(arguments: ["full", "open"])
    func theVectorChecks(_ name: String) throws {
        let fixture = try TestKit.fixture("service.json")
        let one = try #require((fixture["cases"] as? [String: Any])?[name] as? [String: Any])
        let ask = try #require(DevicesWire.decode(ServiceWire.Ask.self, try JSONSerialization.data(withJSONObject: one["ask"]!)))
        #expect(ask.t == ServiceWire.ask && ask.approval.by == UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))
        #expect((ask.approval.to == nil) == (name == "open") && (ask.approval.from == nil) == (name == "open"))
        let by = try #require(UUID(uuidString: fixture["by"] as! String))
        var approval = ask.approval
        approval.by = by
        #expect(approval.preimage.hex == one["preimage"] as? String)
        #expect(approval.digest.hex == one["digest"] as? String)
        let key = try #require(Data(base64Encoded: fixture["raiseKey"] as! String))
        let signature = try #require(Data(base64Encoded: one["sig"] as! String))
        #expect(approval.verify(signature, key: key))
        var other = approval
        other.made += 1
        #expect(!other.verify(signature, key: key))
        // The phone's answer, as the box and the Mac read it.
        let answer = try #require(DevicesWire.decode(ServiceWire.Answer.self, try JSONSerialization.data(withJSONObject: one["answer"]!)))
        #expect(answer.id == ask.id && answer.by == by && answer.signature.flatMap { Data(base64Encoded: $0) } == signature)
        // Swift's own frame decodes back to the same ask.
        #expect(DevicesWire.decode(ServiceWire.Ask.self, DevicesWire.encode(ask)) == ask)
    }

    /// The ask over (answered elsewhere, timed out): an answer without `by`.
    @Test func overIsAnAnswerWithoutBy() throws {
        let fixture = try TestKit.fixture("service.json")
        let over = try #require(DevicesWire.decode(ServiceWire.Answer.self, try JSONSerialization.data(withJSONObject: fixture["over"]!)))
        #expect(over.t == ServiceWire.answer && over.by == nil && over.signature == nil)
    }
}
