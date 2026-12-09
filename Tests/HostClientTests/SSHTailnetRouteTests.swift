import Foundation
import Testing

@testable import HostClient
@testable import Tailnet

@Suite("ssh over the tailnet")
struct SSHTailnetRouteTests {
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
        #expect(SSHTailnetRoute.decide(host: "mybox.lan", jump: false, keyAlias: false, status: s).isEmpty)
    }

    @Test func itsNodeOnlineOverInstalledTailscaleChangesNothing() throws {
        let s = try Self.status([("mybox", "100.64.0.2", true, 1), ("mybox-kore", "100.64.0.3", false, 1)])
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: s).isEmpty)
    }

    @Test func itsNodeOfflineMovesToTheSameBoxsOtherTailscaleNode() throws {
        let s = try Self.status([("mybox", "100.64.0.2", false, 1), ("mybox", "100.64.0.6", true, 1), ("other", "100.64.0.4", true, 1)])
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: s) == ["-o", "HostName=100.64.0.6", "-o", "HostKeyAlias=100.64.0.2"])
        #expect(SSHTailnetRoute.decide(host: "mybox.tail1.ts.net", jump: false, keyAlias: false, status: s).prefix(2) == ["-o", "HostName=100.64.0.6"])
    }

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
        let up = try Self.status([("mybox", "100.64.0.2", true, 1), ("renamed", "100.64.0.5", true, 1)])
        #expect(SSHTailnetRoute.route(host: "100.64.0.2", jump: false, keyAlias: false, status: up, known: [installed]).target == nil)
    }

    @Test func theNodeTheLinkIsOnBeatsAStaleOnlineList() throws {
        let stale = try Self.status([("mybox", "100.64.0.2", true, 1), ("renamed", "100.64.0.5", false, 1)])
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: stale, live: "nodekey:renamed1")
            == ["-o", "HostName=100.64.0.5", "-o", "HostKeyAlias=100.64.0.2"])
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: stale, live: "nodekey:mybox0").isEmpty)
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: stale, live: "nodekey:gone").isEmpty)
    }

    @Test func anotherUsersNodeByTheNameIsNeverTaken() throws {
        let s = try Self.status([("mybox", "100.64.0.2", false, 1), ("mybox", "100.64.0.3", true, 2)])
        #expect(SSHTailnetRoute.decide(host: "100.64.0.2", jump: false, keyAlias: false, status: s).isEmpty)
    }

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
