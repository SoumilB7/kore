import Foundation
import HostClient
import LinkProtocol
import src
import Testing

@MainActor
@Suite(.serialized)
struct ReplicaS4aClientTests {
    final class Dials {
        var hosts: [FakeHost] = []
    }

    func welcome(_ host: FakeHost, epoch: String) {
        host.send(json: [
            "t": "welcome", "proto": ["major": 1, "minor": 10], "epoch": epoch,
            "host": ["name": "mybox", "koreVersion": "1", "kind": "box"], "providers": [],
            "policy": ["sendMaxLevel": 4, "control": "full"], "caps": ["tx", "control", "stream"],
        ])
    }

    func at(_ hello: [String: Any]?) -> [String: Any]? { (hello?["client"] as? [String: Any])?["at"] as? [String: Any] }

    @Test func aLinkBackNamesWhatItHoldsAndTakesOnlyWhatChanged() async throws {
        let dials = Dials()
        let connection = HostConnection(alias: "mybox", cache: HostCache(alias: "mybox", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            return client
        }
        connection.backoff = [.milliseconds(50)]
        connection.retain()
        defer { connection.release() }
        #expect(await until { dials.hosts.count == 1 })
        let hello = await dials.hosts[0].handshake(windows: [Fixture.window(["c1", "c2"])], chats: [Fixture.meta("c1"), Fixture.meta("c2")])
        #expect(hello != nil && at(hello) == nil)
        #expect(await until { connection.isOnline })
        dials.hosts[0].send(.delta(rev: 5, windows: nil, chats: [Fixture.meta("c1", title: "Renamed")], removed: nil))
        #expect(await until { connection.chats["c1"]?.title == "Renamed" })
        #expect(connection.boxAt == .init(epoch: "e1", rev: 5))
        var told = 0
        connection.onTabs("s4a") { told += 1 }

        dials.hosts[0].close()
        #expect(await until { dials.hosts.count == 2 })
        let back = dials.hosts[1]
        back.send(.challenge(nonce: "bm9uY2U="))
        let again = await back.next("hello")
        #expect(at(again)?["epoch"] as? String == "e1" && at(again)?["rev"] as? Int == 5)
        welcome(back, epoch: "e1")
        back.send(.delta(rev: 7, windows: nil, chats: [Fixture.meta("c3")], removed: ["c2"], since: 5))
        #expect(await until { connection.isOnline })
        #expect(Set(connection.chats.keys) == ["c1", "c3"] && connection.chats["c1"]?.title == "Renamed")
        #expect(connection.boxAt == .init(epoch: "e1", rev: 7) && told > 0)

        back.close()
        #expect(await until { dials.hosts.count == 3 })
        let odd = dials.hosts[2]
        odd.send(.challenge(nonce: "bm9uY2U="))
        #expect(at(await odd.next("hello"))?["rev"] as? Int == 7)
        welcome(odd, epoch: "e1")
        odd.send(.delta(rev: 9, windows: nil, chats: nil, removed: nil, since: 6))
        try #require(await until { dials.hosts.count == 4 })
        #expect(connection.boxAt == nil)
        let fresh = dials.hosts[3]
        fresh.send(.challenge(nonce: "bm9uY2U="))
        let last = await fresh.next("hello")
        #expect(last != nil && at(last) == nil)
    }

    @Test func aCheckWaitsFourRoundTripsOnASlowLink() async throws {
        final class Time: @unchecked Sendable { var at = ContinuousClock.now }
        final class Waits: @unchecked Sendable { var all: [Duration] = [] }
        let time = Time(), waits = Waits()
        let dials = Dials()
        let connection = HostConnection(alias: "mybox", cache: HostCache(alias: "mybox", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            return client
        }
        connection.backoff = [.milliseconds(50)]
        connection.now = { time.at }
        connection.retain()
        defer { connection.release() }
        #expect(await until { dials.hosts.count == 1 })
        let host = dials.hosts[0]
        _ = await host.handshake(windows: [Fixture.window(["c1"])], chats: [Fixture.meta("c1")])
        #expect(await until { connection.isOnline })
        connection.sleep = { wait in
            await MainActor.run { waits.all.append(wait) }
            try? await Task.sleep(for: .seconds(3600))
        }
        connection.probe("test")
        let ask = try #require(await host.next("cmd"))
        #expect(await until { waits.all.contains(connection.probeWait) } && connection.roundTrip == nil)
        time.at += .seconds(3)
        host.send(json: ["t": "result", "ok": true, "id": ask["id"] ?? "", "folders": [[String: Any]]()])
        #expect(await until { connection.roundTrip == .seconds(3) })
        connection.probe("test")
        _ = await host.next("cmd")
        #expect(await until { waits.all.contains(.seconds(12)) }, "\(waits.all)")
    }

    @Test func theMacSaysItsRoundTripAndWhetherItsLinkDropped() async throws {
        final class Time: @unchecked Sendable { var at = ContinuousClock.now }
        let time = Time()
        let dials = Dials()
        let connection = HostConnection(alias: "mybox", cache: HostCache(alias: "mybox", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            return client
        }
        connection.backoff = [.milliseconds(50)]
        connection.now = { time.at }
        connection.flakyFor = .milliseconds(300)
        connection.retain()
        defer { connection.release() }
        let paced = ["tx", "control", "stream", LinkPace.cap]
        #expect(await until { dials.hosts.count == 1 })
        var host = dials.hosts[0]
        _ = await host.handshake(windows: [Fixture.window(["c1"])], chats: [Fixture.meta("c1")], caps: paced)
        #expect(await until { connection.isOnline })
        struct CheckUnasked: Error {}
        func check(_ rtt: Duration) async throws {
            connection.probe("test")
            guard let ask = await host.next("cmd") else { throw CheckUnasked() }
            time.at += rtt
            let before = connection.roundTrip
            host.send(json: ["t": "result", "ok": true, "id": ask["id"] ?? "", "folders": [[String: Any]]()])
            #expect(await until { connection.roundTrip != before })
        }
        try await check(.milliseconds(20))
        var said = try #require(await host.next(LinkPace.type))
        #expect(said["rtt"] as? Int == 20 && said["flaky"] as? Bool == false && connection.paceSaid == .quick)
        try await check(.milliseconds(30))
        try await check(.milliseconds(600))
        said = try #require(await host.next(LinkPace.type))
        #expect((said["rtt"] as? Int ?? 0) >= 80 && connection.paceSaid == .slow)
        for _ in 0..<5 { try await check(.milliseconds(1)) }
        #expect(connection.paceSaid == .quick)
        _ = try #require(await host.next(LinkPace.type))
        try await Task.sleep(for: .milliseconds(50))
        #expect(host.inbox.allSatisfy { $0["t"] as? String != LinkPace.type }, "said twice for one pace")

        host.close()
        #expect(await until { dials.hosts.count == 2 })
        host = dials.hosts[1]
        _ = await host.handshake(windows: [Fixture.window(["c1"])], chats: [Fixture.meta("c1")], caps: paced)
        said = try #require(await host.next(LinkPace.type))
        #expect(said["flaky"] as? Bool == true && connection.paceSaid == .slow)
        time.at += .seconds(1)
        said = try #require(await host.next(LinkPace.type, within: 5))
        #expect(said["flaky"] as? Bool == false && connection.paceSaid == .quick)

        host.close()
        #expect(await until { dials.hosts.count == 3 })
        host = dials.hosts[2]
        _ = await host.handshake(windows: [Fixture.window(["c1"])], chats: [Fixture.meta("c1")])
        #expect(await until { connection.isOnline })
        try await check(.milliseconds(5))
        try await Task.sleep(for: .milliseconds(100))
        #expect(host.inbox.allSatisfy { $0["t"] as? String != LinkPace.type })
    }

    @Test func anUnknownReferenceIsAskedOnceMoreAfterTheNextState() async throws {
        let dials = Dials()
        let connection = HostConnection(alias: "mybox", cache: HostCache(alias: "mybox", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            return client
        }
        connection.backoff = [.milliseconds(50)]
        connection.retain()
        defer { connection.release() }
        #expect(await until { dials.hosts.count == 1 })
        let host = dials.hosts[0]
        _ = await host.handshake(windows: [Fixture.window(["c1"])], chats: [Fixture.meta("c1")])
        #expect(await until { connection.isOnline })
        func unknown(_ id: Any) { host.send(json: ["t": "result", "id": id, "ok": false, "code": "unknown.ref", "message": "This box doesn't know that chat."]) }

        let asking = Task { await connection.call("c2", .interrupt) }
        let first = try #require(await host.next("chat.call"))
        unknown(first["id"] ?? "")
        #expect(await host.next("chat.call", within: 0.3) == nil)
        host.send(.delta(rev: 2, windows: nil, chats: [Fixture.meta("c2")], removed: nil))
        let again = try #require(await host.next("chat.call"))
        #expect(again["id"] as? String == first["id"] as? String)
        host.send(json: ["t": "result", "id": again["id"] ?? "", "ok": true])
        #expect(await asking.value.ok)

        let twice = Task { await connection.call("c9", .interrupt) }
        let one = try #require(await host.next("chat.call"))
        unknown(one["id"] ?? "")
        host.send(.delta(rev: 3, windows: nil, chats: nil, removed: nil))
        let two = try #require(await host.next("chat.call"))
        unknown(two["id"] ?? "")
        let result = await twice.value
        #expect(!result.ok && result.code == .unknownRef)
        host.send(.delta(rev: 4, windows: nil, chats: nil, removed: nil))
        #expect(await host.next("chat.call", within: 0.3) == nil)
    }
}
