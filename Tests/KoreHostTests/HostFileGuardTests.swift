import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("kore-host, a helper's file guard", .serialized)
@MainActor
struct HostFileGuardTests {
    static let opener = ArsenalOpener(by: "4F1C2A9E-77D0-4C51-9B1A-2E6F0B7C9D10", turn: "msg_01")

    func rig(_ backend: StreamStandIn, _ launched: Launched) throws -> (HostRig, HostChat) {
        let rig = try HostRig()
        try rig.host.start()
        rig.host.services.backend = { _, options in
            launched.guards.append(options.guardFiles)
            return backend
        }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku"))
        return (rig, hc)
    }

    final class Launched { var guards: [Bool] = [] }

    @Test func aClientsOpenerIsKeptSaidAndGuardsTheCLIUntilTakenOver() async throws {
        let backend = StreamStandIn()
        let launched = Launched()
        let (rig, hc) = try rig(backend, launched)
        defer { rig.finish() }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)

        #expect(try await client.call(hc.id, .setOpener(Self.opener)).ok)
        #expect(hc.record.opener == Self.opener && HostMeta.meta(hc, raise: true).opener == Self.opener && !hc.cliRunning)
        client.send(ChatFollow(chatId: hc.id, after: nil, log: nil))
        try await until { backend.calls.contains("start") }
        #expect(launched.guards == [true])

        #expect(try await client.call(hc.id, .setOpener(nil)).ok)
        try await until { backend.calls.contains("guard false") }
        #expect(hc.record.opener == nil && HostMeta.meta(hc, raise: true).opener == nil)
        #expect(try await client.call(hc.id, .setOpener(Self.opener, saw: hc.openerGen)).ok)
        try await until { backend.calls.contains("guard true") }

        #expect(try await client.call(hc.id, .setOpener(ArsenalOpener(by: "a b", turn: nil))).code == .invalid)
        #expect(try await client.call(hc.id, .setOpener(ArsenalOpener(by: "k1", turn: "one\ntwo"))).code == .invalid)
        #expect(hc.record.opener == Self.opener)

        let id = hc.id
        client.close()
        rig.restart()
        rig.host.services.backend = { _, options in
            launched.guards.append(options.guardFiles)
            return backend
        }
        let again = try #require(rig.host.chat(id))
        #expect(again.record.opener == Self.opener)
        let chat = again.live(services: rig.host.services)
        #expect(chat.opener == Self.opener)
        launched.guards = []
        _ = chat.connect()
        #expect(launched.guards == [true])
    }

    @Test func aNewChatMadeWithAnOpenerIsGuardedFromItsFirstCommand() throws {
        let backend = StreamStandIn()
        let launched = Launched()
        let (rig, _) = try rig(backend, launched)
        defer { rig.finish() }
        let hc = try #require(
            rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil, settings: ChatSettings(opener: Self.opener)))
        #expect(hc.record.opener == Self.opener)
        _ = hc.live(services: rig.host.services).connect()
        #expect(launched.guards == [true])
        var bad = ChatSettings()
        bad.opener = ArsenalOpener(by: "../x y", turn: nil)
        #expect(!bad.plain && bad.linkable.opener == nil)
        #expect(hc.settings.opener == nil)
    }

    @Test func aHelperTheBoxsOwnArsenalOpensIsGuarded() async throws {
        let made = HostArsenalTests.Made()
        let (rig, hc, _) = try HostArsenalTests().rig(made)
        defer { rig.finish() }
        var launched: [Bool] = []
        rig.host.services.backend = { _, options in
            launched.append(options.guardFiles)
            let backend = BusyStandIn()
            made.all.append(backend)
            return backend
        }
        rig.host.arsenalSaid("drive", hc)
        let me = try HostArsenalTests().caller(rig, hc)
        let opened = HostArsenalTests.data(await HostArsenalTests().ask("kore_new_chat", me, socket: rig.paths.agentSocket.path, ["text": "tidy up"]).text)
        let id = try #require(opened["chat"] as? String, "\(opened)")
        let helper = try #require(rig.host.chat(id))
        #expect(helper.record.opener?.by == hc.id && HostMeta.meta(helper, raise: true).opener?.by == hc.id)
        #expect(launched == [true], "its CLI started guarded")
        #expect(hc.record.opener == nil && hc.chat?.opener == nil)
    }
}
