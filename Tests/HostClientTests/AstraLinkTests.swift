import Foundation
import HostClient
import LinkProtocol
import Synchronization
import Tailnet
import Testing

@MainActor
@Suite("astra: the box link recovers", .serialized, .timeLimit(.minutes(1)))
struct AstraLinkTests {
    struct Boom: Error {}

    @Test(arguments: [TailnetChooser.Installed.missing(.absent), .state(.stopped)])
    func aHelperThatFailsItsFirstStartIsTriedAgain(_ installed: TailnetChooser.Installed) async {
        let root = netScratch()
        let defaults = suite()
        let calls = EnvCalls()
        let tries = Mutex(0)
        let (net, settled) = netSwitch(defaults, root: root) {
            var env = fakeEnv(installed, sidecar: FakeTailnet(peers: []), root: root, defaults: defaults, calls: calls)
            let made = env.sidecar
            env.sidecar = { key in
                guard tries.withLock({ $0 += 1; return $0 }) > 1 else { throw Boom() }
                return try made(key)
            }
            return env
        }
        var waits: [(seconds: TimeInterval, work: @MainActor () -> Void)] = []
        net.schedule = { seconds, work in
            waits.append((seconds, work))
            return {}
        }
        net.set(true)
        await settled.next { $0 == "chose" }
        #expect(net.state != .sidecar && tries.withLock { $0 } == 1)
        let restart = waits.lastIndex { $0.seconds == KoreNetSwitch.helperRestartWaits[0] }
        #expect(restart != nil, "no restart armed after a failed first start (\(net.state))")
        guard let restart else { return }
        waits.remove(at: restart).work()
        await settled.next { $0 == "chose" }
        #expect(net.state == .sidecar && tries.withLock { $0 } == 2)
        net.set(false)
    }

    @Test func aBoxPreviewAsksForNoMoreThanAFrameHolds() async throws {
        var hosts: [FakeHost] = []
        let connection = HostConnection(alias: "f080", cache: HostCache(alias: "f080", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            hosts.append(host)
            return client
        }
        connection.retain()
        defer { connection.release() }
        #expect(await until { hosts.count == 1 })
        _ = try #require(await hosts[0].handshake(windows: [], chats: []))
        #expect(await until { connection.isOnline })
        async let read = connection.read("/home/me/app/big.log", max: nil, base: nil)
        let cmd = await hosts[0].take("cmd")
        let body = try #require(cmd["cmd"] as? [String: Any])
        let most = try #require(body["max"] as? Int)
        #expect(body["type"] as? String == "fs.read" && most <= LinkFrame.outboundMax - 64 * 1024)
        hosts[0].send(json: ["t": "result", "id": cmd["id"] ?? "", "ok": true, "kind": "text", "size": 1_572_864, "text": "line\n", "truncated": true, "mtime": 7])
        let got = try (await read).get()
        #expect(got.truncated && connection.isOnline)
    }
}

