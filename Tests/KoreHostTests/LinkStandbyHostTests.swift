import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// Make before break on the box (0.3.14, the replica doc's §7b; reconnect RCA cause 2): a Mac's
/// KoreNet link dialled beside its live SSH one stands by (the SSH link isn't replaced, nothing
/// is routed to the new one) until the Mac's `link.take`; then the box routes to the new one and
/// the old one is retired until the Mac closes it. A box from before replaces as it did.
@Suite("make before break on the box", .serialized)
@MainActor
struct LinkStandbyHostTests {
    func up(_ rig: NetRig, _ device: Device, route: Binding.Route = .tailnet, linkCaps: [String]? = nil) async throws -> Dialled {
        let dialled = try rig.dial(device, route: route, linkCaps: linkCaps)
        try await dialled.until { dialled.types.contains("snapshot") || dialled.closed != nil }
        #expect(dialled.up, "\(dialled.closed ?? "")")
        return dialled
    }

    /// What the box would route a Mac-only call to, by route.
    func routed(_ rig: NetRig) -> [Binding.Route] { rig.rig.host.fullClients.map(\.route) }

    @Test func aLinkBesideStandsByUntilItTakesOver() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        try rig.allow(mac)
        let overSSH = try await up(rig, mac, route: .ssh)
        let welcome = try #require(overSSH.got.compactMap { try? LinkMessage.decode($0) }.compactMap { if case .welcome(let w) = $0 { w } else { nil } }.first)
        #expect(welcome.caps.contains(LinkStandby.cap))

        // Beside it: both up, the SSH one still the one routed to.
        let beside = try await up(rig, mac, linkCaps: [LinkStandby.hint])
        #expect(rig.rig.host.provenClients.count == 2 && routed(rig) == [.ssh])
        for _ in 0..<50 {
            overSSH.pump()
            await Task.yield()
        }
        #expect(overSSH.closed == nil && !overSSH.got.contains { (try? LinkMessage.decode($0)) == .bye(.replaced) })

        // Its take: routed to it from now; the SSH one kept (retired) until the Mac closes it.
        try beside.sendRaw(LinkStandby.take)
        try await beside.until { routed(rig) == [.tailnet] }
        #expect(rig.rig.host.provenClients.count == 2 && rig.rig.host.provenClients.first { $0.route == .ssh }?.retired == true)
        #expect(overSSH.closed == nil)
        overSSH.session.close("quit")
        try await beside.until { rig.rig.host.provenClients.count == 1 }
        #expect(routed(rig) == [.tailnet])
        beside.session.close("quit")
    }

    /// Without the hint, or at a box from before, a tailnet link replaces the SSH one at once,
    /// as it always did (the Mac keeps today's move with such a box: no `beside` in its welcome).
    @Test func noHintOrABoxFromBeforeReplacesAsBefore() async throws {
        for offers in [true, false] {
            let rig = try await NetRig.make()
            defer { rig.finish() }
            rig.rig.host.offersStandby = offers
            let mac = Device("mac")
            try rig.allow(mac)
            let overSSH = try await up(rig, mac, route: .ssh)
            let welcome = try #require(overSSH.got.compactMap { try? LinkMessage.decode($0) }.compactMap { if case .welcome(let w) = $0 { w } else { nil } }.first)
            #expect(welcome.caps.contains(LinkStandby.cap) == offers)
            let overTailnet = try await up(rig, mac, linkCaps: offers ? nil : [LinkStandby.hint])
            try await overSSH.until { overSSH.closed != nil }
            #expect(overSSH.got.contains { (try? LinkMessage.decode($0)) == .bye(.replaced) }, "offers \(offers)")
            #expect(routed(rig) == [.tailnet])
            overTailnet.session.close("quit")
        }
    }
}
