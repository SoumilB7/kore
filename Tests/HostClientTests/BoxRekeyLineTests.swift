import Foundation
import Testing

@testable import HostClient
@testable import LinkProtocol

/// RC1 (Edge Cases link-security LS2-1b, 2026-12-04): a Mac's KoreNet key replaced on a box over
/// SSH is said on the owner's box line, whoever did it (`kore-host facts`' `rekeyed`).
@Suite("Box rekey line")
struct BoxRekeyLineTests {
    @Test func aRekeyOnTheBoxIsSaidOnItsLine() {
        var box = BoxList.Box(alias: "mybox")
        box.status = .ready
        var machine = BoxMachine()
        var facts = AgentFacts()
        machine.facts = facts
        box.machine = machine
        #expect(box.note?.line.contains("replaced") != true)
        facts.rekeyed = ["MacBook's key was replaced over SSH at 10:42 UTC"]
        machine.facts = facts
        box.machine = machine
        #expect(box.note?.line == "On mybox: MacBook's key was replaced over SSH at 10:42 UTC")
    }
}
