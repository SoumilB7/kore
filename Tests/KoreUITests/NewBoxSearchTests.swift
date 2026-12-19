import Foundation
import Testing

@testable import HostClient
@testable import KoreUI

@MainActor
@Suite("New box…")
struct NewBoxSearchTests {
    @MainActor final class Tailnet {
        var nodes = ["old", "tailscale"]
        var listening: Set<String> = ["old"]
        var ticks = 0
        var held = false
        var waiting: CheckedContinuation<Void, Never>?

        var search: TailnetClaims.Search {
            TailnetClaims.Search(
                reaches: { true }, nodes: { self.nodes },
                listening: { keys in
                    keys.filter(self.listening.contains).map { TailnetBox(name: $0, address: "100.64.0.\($0.count)", nodeKey: $0, login: "me") }
                },
                hold: { self.held = $0 }, readStatus: {})
        }

        func pause() async {
            ticks += 1
            await withCheckedContinuation { waiting = $0 }
        }

        func tick() {
            waiting?.resume()
            waiting = nil
        }
    }

    @Test func aBoxThatStartsListeningOnANodeAlreadyThereIsFound() async {
        let net = Tailnet()
        let claims = TailnetClaims(search: { net.search }, pause: { await net.pause() })
        let found = Task { await claims.newBox() }
        #expect(await until { net.ticks == 1 })
        #expect(net.held)
        net.tick()
        #expect(await until { net.ticks == 2 })
        net.listening.insert("tailscale")
        net.tick()
        #expect(await found.value?.nodeKey == "tailscale")
        #expect(!net.held)
    }

    @Test func aBoxAlreadyListeningWhenItOpensIsNotTaken() async {
        let net = Tailnet()
        let claims = TailnetClaims(search: { net.search }, pause: { await net.pause() })
        let found = Task { await claims.newBox() }
        #expect(await until { net.ticks == 1 })
        claims.cancel()
        net.tick()
        #expect(await found.value == nil)
    }

    private func until(_ check: () -> Bool) async -> Bool {
        for _ in 0..<10_000 {
            if check() { return true }
            await Task.yield()
        }
        return check()
    }
}
