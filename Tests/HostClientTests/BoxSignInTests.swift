import Foundation
import HostClient
import LinkProtocol
import Testing

@MainActor
@Suite("a box sign-in")
struct BoxSignInTests {
    @MainActor final class Ended {
        var line: String??
    }

    @Test func aSignInFailingAfterItsPageEndsTheWait() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("boxsignin-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, host) = FakeHost.pair()
        let connection = HostConnection(alias: "signin", cache: HostCache(alias: "signin", root: root)) { client }
        connection.retain()
        defer { connection.release() }
        _ = await host.handshake(windows: [], chats: [])
        #expect(await until { connection.isOnline })
        let ended = Ended()
        Task { ended.line = .some(await connection.accounts.signInToEnd("codex")) }
        let asked = await host.take("cmd")
        let id = asked["id"] as? String ?? ""
        host.send(.result(.init(id: id, ok: true, message: "https://auth.openai.com/codex/device code ABCD-1234")))
        #expect(await until { connection.accounts.line("codex").step != .starting })
        host.send(.result(.init(id: id, ok: false, code: .invalid, message: "Sign-in timed out.")))
        #expect(await until { ended.line != nil })
        #expect(ended.line == .some("Sign-in timed out."))
    }
}
