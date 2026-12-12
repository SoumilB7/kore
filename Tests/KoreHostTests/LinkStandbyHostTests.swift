import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("make before break on the box", .serialized)
@MainActor
struct LinkStandbyHostTests {
    func up(_ rig: NetRig, _ device: Device, route: Binding.Route = .tailnet, linkCaps: [String]? = nil) async throws -> Dialled {
        let dialled = try rig.dial(device, route: route, linkCaps: linkCaps)
        try await dialled.until { dialled.types.contains("snapshot") || dialled.closed != nil }
        #expect(dialled.up, "\(dialled.closed ?? "")")
        return dialled
    }

    func routed(_ rig: NetRig) -> [Binding.Route] { rig.rig.host.fullClients.map(\.route) }

    @Test func aLinkBesideStandsByUntilItTakesOver() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        try rig.allow(mac)
        let overSSH = try await up(rig, mac, route: .ssh)
        let welcome = try #require(overSSH.got.compactMap { try? LinkMessage.decode($0) }.compactMap { if case .welcome(let w) = $0 { w } else { nil } }.first)
        #expect(welcome.caps.contains(LinkStandby.cap))

        let beside = try await up(rig, mac, linkCaps: [LinkStandby.hint])
        #expect(rig.rig.host.provenClients.count == 2 && routed(rig) == [.ssh])
        for _ in 0..<50 {
            overSSH.pump()
            await Task.yield()
        }
        #expect(overSSH.closed == nil && !overSSH.got.contains { (try? LinkMessage.decode($0)) == .bye(.replaced) })

        try beside.sendRaw(LinkStandby.take)
        try await beside.until { routed(rig) == [.tailnet] }
        #expect(rig.rig.host.provenClients.count == 2 && rig.rig.host.provenClients.first { $0.route == .ssh }?.retired == true)
        #expect(overSSH.closed == nil)
        overSSH.session.close("quit")
        try await beside.until { rig.rig.host.provenClients.count == 1 }
        #expect(routed(rig) == [.tailnet])
        beside.session.close("quit")
    }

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
