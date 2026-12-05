import Foundation
import Testing

@testable import HostClient

/// Link security (0.3.12) in Devices' words, from the picture alone.
@Suite("Devices: link security words")
struct LinkSecurityPictureTests {
    func row(_ facts: BoxFacts) -> DeviceRow? {
        DevicesPicture.make(
            net: NetFacts(on: true, state: .installed, status: nil), macName: "MacBook", boxes: [facts], phones: [], addUntil: nil, refusals: [],
            signingIn: false, nudge: false, now: Date()
        ).devices.first
    }

    /// RC7 (LS4-9): a box running a pushed build no release key signed says so, and who pushed
    /// it, while it's linked; a release in its place (no `unsignedBy`) says nothing.
    @Test func aBoxOnAnUnsignedBuildSaysWhoPushedIt() throws {
        var facts = BoxFacts(key: "mybox", name: "mybox")
        facts.online = true
        facts.route = .net
        facts.unsigned = "Soumil's MacBook Air"
        #expect(DevicesWords.detail(try #require(row(facts)), now: Date()) == "unsigned build from Soumil's MacBook Air")
        facts.unsigned = nil
        #expect(DevicesWords.detail(try #require(row(facts)), now: Date()) != "unsigned build from Soumil's MacBook Air")
    }
}
