import Foundation
import Testing

@testable import HostClient
@testable import Tailnet

/// SSH to a box at a tailnet address follows the box's Tailscale nodes (KoreNet review item 3),
/// and never rides Kore's own tailnet: KoreNet carries Kore's traffic only (owner, 0.3.10b).
@Suite("ssh over the tailnet")
struct SSHTailnetRouteTests {
    /// A LocalAPI status: this Mac, and peers as (name, ip, online, user).
    static func status(_ peers: [(String, String, Bool, Int)], suffix: String = "tail1.ts.net") throws -> TailnetStatus {
        var map: [String: Any] = [:]
        for (i, p) in peers.enumerated() {
            map["k\(i)"] = ["PublicKey": "nodekey:\(p.0)\(i)", "TailscaleIPs": [p.1], "Online": p.2, "UserID": p.3, "HostName": p.0, "OS": "linux"]
        }
        let json: [String: Any] = [
            "BackendState": "Running", "Peer": map,
            "Self": ["PublicKey": "nodekey:mac", "TailscaleIPs": ["100.64.0.9"], "UserID": 1, "DNSName": "mac.\(suffix)."],
        ]
        return try JSONDecoder().decode(TailnetStatus.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func aLANHostIsLeftAsTheUserSetIt() throws {
        let s = try Self.status([("mybox", "100.64.0.2", true, 1)])
        #expect(SSHTailnetRoute.decide(host: "192.168.1.11", jump: false, keyAlias: false, status: s).isEmpty)
        // A LAN name whose first label is a peer's isn't a MagicDNS name.
        #expect(SSHTailnetRoute.decide(host: "mybox.lan", jump: false, keyAlias: false, status: s).isEmpty)
    }

    @Test func itsNodeOnlineOverInstalledTailscaleChangesNothing() throws {
        let s = try Self.status([("mybox", "100.64.0.2", true, 1), ("mybox-kore", "100.64.0.3", false, 1)])
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: s).isEmpty)
    }

    @Test func itsNodeOfflineMovesToTheSameBoxsOtherTailscaleNode() throws {
        let s = try Self.status([("mybox", "100.64.0.2", false, 1), ("mybox", "100.64.0.6", true, 1), ("other", "100.64.0.4", true, 1)])
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: s) == ["-o", "HostName=100.64.0.6", "-o", "HostKeyAlias=100.64.0.2"])
        // By its MagicDNS name, the same.
        #expect(SSHTailnetRoute.decide(host: "mybox.tail1.ts.net", jump: false, keyAlias: false, status: s).prefix(2) == ["-o", "HostName=100.64.0.6"])
    }

    /// 0.3.10b (KoreNet carries Kore only): a box's Kore node (`<name>-kore`) answers 47470 alone,
    /// so SSH is never sent there, as the alias's sibling, a known node or the node its link is on.
    @Test func aBoxsKoreNodeNeverTakesSSH() throws {
        let s = try Self.status([("mybox", "100.64.0.2", false, 1), ("mybox-kore", "100.64.0.3", true, 1)])
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: s).isEmpty)
        let own = BoxNodes.Candidate(key: "nodekey:mybox-kore1", address: "100.64.0.3", name: "mybox-kore", known: true)
        #expect(SSHTailnetRoute.route(host: "100.64.0.2", jump: false, keyAlias: false, status: s, known: [own]).target == nil)
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: s, live: "nodekey:mybox-kore1").isEmpty)
    }

    @Test func aBoxsKnownTailscaleNodeIsTaken() throws {
        let s = try Self.status([("mybox", "100.64.0.2", false, 1), ("mybox-kore", "100.64.0.3", true, 1), ("renamed", "100.64.0.5", true, 1)])
        let own = BoxNodes.Candidate(key: "nodekey:mybox-kore1", address: "100.64.0.3", name: "mybox-kore", known: true)
        let installed = BoxNodes.Candidate(key: "nodekey:renamed2", address: "100.64.0.5", name: "renamed", known: true)
        #expect(SSHTailnetRoute.route(host: "100.64.0.2", jump: false, keyAlias: false, status: s, known: [own, installed]).target == "100.64.0.5")
        // Its node online: as the alias says.
        let up = try Self.status([("mybox", "100.64.0.2", true, 1), ("renamed", "100.64.0.5", true, 1)])
        #expect(SSHTailnetRoute.route(host: "100.64.0.2", jump: false, keyAlias: false, status: up, known: [installed]).target == nil)
    }

    /// The control server lists the alias's node online seconds late, and the box's KoreNet link is
    /// up on its other Tailscale node: SSH goes there, the node proven reachable this moment.
    @Test func theNodeTheLinkIsOnBeatsAStaleOnlineList() throws {
        let stale = try Self.status([("mybox", "100.64.0.2", true, 1), ("renamed", "100.64.0.5", false, 1)])
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: stale, live: "nodekey:renamed1")
            == ["-o", "HostName=100.64.0.5", "-o", "HostKeyAlias=100.64.0.2"])
        // On the alias's own node: as it is.
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: stale, live: "nodekey:mybox0").isEmpty)
        // A link node the status doesn't list (gone): the status decides, as before.
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: stale, live: "nodekey:gone").isEmpty)
    }

    @Test func anotherUsersNodeByTheNameIsNeverTaken() throws {
        let s = try Self.status([("mybox", "100.64.0.2", false, 1), ("mybox", "100.64.0.3", true, 2)])
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: s).isEmpty)
    }

    /// 0.3.10b: no route ever goes through `kore-tailnet` (its `nc` relay is gone).
    @Test func noRouteGoesThroughKoresOwnTailnet() throws {
        let s = try Self.status([("mybox", "100.64.0.2", false, 1), ("mybox", "100.64.0.6", true, 1)])
        for options in [
            SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: s),
            SSHTailnetRoute.decide(host: "mybox.tail1.ts.net", jump: false, keyAlias: true, status: s),
        ] {
            #expect(!options.contains { $0.hasPrefix("ProxyCommand") || $0.contains("kore-tailnet") }, "\(options)")
        }
    }

    @Test func aJumpHostsRouteAndAnUnreadTailnetAreLeftAlone() throws {
        let s = try Self.status([("mybox", "100.64.0.2", false, 1), ("mybox", "100.64.0.3", true, 1)])
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: true, keyAlias: false, status: s).isEmpty)
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: nil).isEmpty)
    }
}
