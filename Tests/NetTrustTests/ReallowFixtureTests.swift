import Foundation
import KoreTrust
import Testing

/// `box-trust.json` (made by an independent generator): the re-allow's bytes come out the same,
/// its fixed signature checks against the key that made it and not over another epoch, and the
/// box's answer naming a device kept out carries that epoch (S5).
@Suite("re-allow fixture")
struct ReallowFixtureTests {
    @Test func theVectorChecks() throws {
        let fixture = try TestKit.fixture("box-trust.json")
        let box = try #require(UUID(uuidString: fixture["box"] as! String))
        let device = try #require(UUID(uuidString: fixture["device"] as! String))
        let epoch = try #require(fixture["epoch"] as? Int)
        #expect(Reallow.preimage(box: box, device: device, epoch: epoch).hex == fixture["preimage"] as? String)
        #expect(Reallow.digest(box: box, device: device, epoch: epoch).hex == fixture["digest"] as? String)
        let key = try #require(Data(base64Encoded: fixture["approvalKey"] as! String))
        let sig = try #require(Data(base64Encoded: fixture["sig"] as! String))
        #expect(IdentityProof.verify(sig, over: Reallow.digest(box: box, device: device, epoch: epoch), key: key))
        #expect(!IdentityProof.verify(sig, over: Reallow.digest(box: box, device: device, epoch: epoch + 1), key: key))
        let ask = try #require(DevicesWire.decode(Reallow.Ask.self, try JSONSerialization.data(withJSONObject: fixture["ask"]!)))
        #expect(ask.t == Reallow.ask && ask.device == device && ask.epoch == epoch && Data(base64Encoded: ask.sig) == sig)
        #expect(DevicesWire.decode(Reallow.Ask.self, DevicesWire.encode(ask)) == ask)
        let kept = try #require(DevicesWire.decode(DevicesWire.Result.self, try JSONSerialization.data(withJSONObject: fixture["kept"]!)))
        #expect(kept.revoked?.first.map { $0.id == device && $0.epoch == epoch } == true)
    }
}
