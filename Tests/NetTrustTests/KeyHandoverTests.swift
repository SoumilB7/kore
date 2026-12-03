import Foundation
import KoreTrust
import Testing

/// The key handover (RC1): its signed bytes, and what a peer's book takes or refuses.
@Suite("key handover")
struct KeyHandoverTests {
    let old = SoftwareIdentity()
    let new = SoftwareIdentity()
    let mac = UUID()
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func records(_ key: some IdentitySigner) -> [DeviceRecord] {
        [TestKit.record(id: mac, kind: .mac, abilities: .run, key: key, owner: true),
         TestKit.record(kind: .box, abilities: .read, key: SoftwareIdentity(), issuedBy: mac)]
    }

    func ask(at: Date? = nil, old: (any IdentitySigner)? = nil, new: (any IdentitySigner)? = nil) throws -> RekeyWire.Ask {
        try RekeyWire.Ask(id: "a1", device: mac, old: old ?? self.old, new: new ?? self.new, at: at ?? now)
    }

    /// The bytes both keys sign, laid out as agreed (the phone checks the same hex).
    @Test func theSignedBytesAreLaidOutAsAgreed() {
        let handover = KeyHandover(
            device: UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!, oldKey: Data([1, 2]), newKey: Data([3]),
            at: Date(timeIntervalSince1970: 1_800_000_000.75))
        let hex = handover.preimage.map { String(format: "%02x", $0) }.joined()
        #expect(hex == "6b6f72652e6b65792d68616e646f7665722e7631" + "00112233445566778899aabbccddeeff"
            + "00000002" + "0102" + "00000001" + "03" + "000000006b49d200")
    }

    /// `rekey.json` (made by an independent generator from bind.json's keys): the same bytes, and
    /// its signatures take.
    @Test func theFixtureVectorChecks() throws {
        let fixture = try TestKit.fixture("rekey.json")
        let data = try JSONSerialization.data(withJSONObject: fixture["ask"]!)
        let ask = try #require(DevicesWire.decode(RekeyWire.Ask.self, data))
        #expect(ask.handover.preimage.hex == fixture["preimage"] as? String)
        #expect(ask.handover.digest.hex == fixture["digest"] as? String)
        #expect(Int(KeyHandover.skew) == fixture["skewSeconds"] as? Int)
        let at = Date(timeIntervalSince1970: TimeInterval(fixture["atSeconds"] as! Int))
        #expect(ask.handover.at == at)
        let bind = try TestKit.fixture("bind.json")
        let client = bind["client"] as! [String: String]
        let old = try SoftwareIdentity(raw: Data(hex: client["privateKey"]!))
        let device = UUID(uuidString: client["device"]!)!
        let book = [TestKit.record(id: device, kind: .mac, abilities: .run, key: old, owner: true)]
        #expect(try RekeyWire.check(ask, proven: device, records: book, now: at.addingTimeInterval(60)) == .swap)
    }

    @Test func theWireRoundTripsAndStillChecks() throws {
        let ask = try ask()
        let data = DevicesWire.encode(ask)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        #expect(json["t"] as? String == "device.rekey")
        #expect(Set((json["handover"] as! [String: Any]).keys) == ["device", "oldKey", "newKey", "at"])
        let back = try #require(DevicesWire.decode(RekeyWire.Ask.self, data))
        #expect(back == ask)
        #expect(try RekeyWire.check(back, proven: mac, records: records(old), now: now) == .swap)
        #expect(DevicesWire.decode(RekeyWire.Result.self, DevicesWire.encode(RekeyWire.Result(id: "a1", ok: true, rev: 4)))?.rev == 4)
    }

    @Test func aHandoverTheBookAlreadyTookIsOkAgain() throws {
        #expect(try RekeyWire.check(ask(), proven: mac, records: records(new), now: now) == .already)
    }

    @Test func onlyTheDeviceItselfOverKoreNet() throws {
        #expect(throws: RekeyWire.Refusal.notThatDevice) { try RekeyWire.check(ask(), proven: UUID(), records: records(old), now: now) }
        #expect(throws: RekeyWire.Refusal.notThatDevice) { try RekeyWire.check(ask(), proven: nil, records: records(old), now: now) }
        #expect(throws: RekeyWire.Refusal.unknownDevice) { try RekeyWire.check(ask(), proven: mac, records: [], now: now) }
    }

    @Test func bothSignaturesMustCheck() throws {
        var forged = try ask()
        forged.newSig = try SoftwareIdentity().sign(forged.handover.digest)
        #expect(throws: RekeyWire.Refusal.badSignature) { try RekeyWire.check(forged, proven: mac, records: records(old), now: now) }
        // Signed by a key the record doesn't hold: a stolen session can't name its own old key.
        let stranger = SoftwareIdentity()
        #expect(throws: RekeyWire.Refusal.notTheCurrentKey) {
            try RekeyWire.check(ask(old: stranger), proven: mac, records: records(old), now: now)
        }
        // Any field changed after signing.
        var moved = try ask()
        moved.handover.at = now.addingTimeInterval(1)
        #expect(throws: RekeyWire.Refusal.badSignature) { try RekeyWire.check(moved, proven: mac, records: records(old), now: now) }
        #expect(throws: RekeyWire.Refusal.badSignature) { try RekeyWire.check(ask(new: old), proven: mac, records: records(old), now: now) }
    }

    /// Five minutes either way; past that the sender reads its clock is off, which way and by how much.
    @Test func aClockOffByMoreThanFiveMinutesSaysSo() throws {
        #expect(try RekeyWire.check(ask(at: now.addingTimeInterval(300)), proven: mac, records: records(old), now: now) == .swap)
        #expect(try RekeyWire.check(ask(at: now.addingTimeInterval(-300)), proven: mac, records: records(old), now: now) == .swap)
        #expect(throws: RekeyWire.Refusal.clockOff(by: 301)) {
            try RekeyWire.check(ask(at: now.addingTimeInterval(301)), proven: mac, records: records(old), now: now)
        }
        #expect(RekeyWire.Refusal.clockOff(by: 301).description == "This Mac's clock is off by 6 min ahead; set it right and try again.")
        #expect(RekeyWire.Refusal.clockOff(by: -3600).description == "This Mac's clock is off by 60 min behind; set it right and try again.")
    }

    /// R1-N1: a record marked an enclave key (enrolled with one, or after its one handover) takes
    /// no handover, whatever both keys signed: only its owner changes it.
    @Test func anEnclaveKeyNeverMovesByAHandover() throws {
        var book = records(old)
        book[0].enclaveKey = true
        #expect(throws: RekeyWire.Refusal.ownerNeeded) { try RekeyWire.check(ask(), proven: mac, records: book, now: now) }
        // Its own answer again still reads ok (the record holds the new key).
        book[0].identityKey = new.publicKey
        #expect(try RekeyWire.check(ask(), proven: mac, records: book, now: now) == .already)
        // A file key said so at enroll, or a record from before 0.3.12: once.
        for marked in [false, nil] as [Bool?] {
            var file = records(old)
            file[0].enclaveKey = marked
            #expect(try RekeyWire.check(ask(), proven: mac, records: file, now: now) == .swap)
        }
        // The mark survives the record's JSON.
        let json = try TrustJSON.encoder().encode(book[0])
        #expect(try TrustJSON.decoder().decode(DeviceRecord.self, from: json).enclaveKey == true)
    }

    /// The one plain line every owner device shows, in local time.
    @Test func aKeyChangeIsSaidPlainly() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)  // 08:00 UTC
        let change = RekeyWire.Changed(device: mac, name: "MacBook", at: at)
        #expect(change.line(zone: TimeZone(identifier: "UTC")!) == "MacBook's key changed at 08:00. If this wasn't you, remove it.")
        #expect(change.line(zone: TimeZone(identifier: "Asia/Kolkata")!) == "MacBook's key changed at 13:30. If this wasn't you, remove it.")
        #expect(DevicesWire.decode(RekeyWire.Changed.self, DevicesWire.encode(change)) == change)
    }

    @Test func aKeyAnotherDeviceHoldsIsRefused() throws {
        var book = records(old)
        book[1].identityKey = new.publicKey
        #expect(throws: RekeyWire.Refusal.keyInUse) { try RekeyWire.check(ask(), proven: mac, records: book, now: now) }
    }
}
