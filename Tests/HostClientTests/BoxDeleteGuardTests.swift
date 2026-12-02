import Foundation
import HostClient
import KoreCore
import KoreHost
import LinkProtocol
import Testing

@testable import src

/// A helper on a box (the Verifier's finding, via Kore-main 2026-12-03): the opener a Mac's chat
/// has goes to the box with it, so the box's CLI asks the owner before deleting; the owner taking
/// it over lets it go there too; the box's own (another client's, its own Arsenal's) comes here.
@Suite("box helper delete guard", .serialized)
@MainActor
struct BoxDeleteGuardTests {
    static let opener = ArsenalOpener(by: "4F1C2A9E-77D0-4C51-9B1A-2E6F0B7C9D10", turn: "msg_01")

    /// The rig's box CLIs, each start's guard kept.
    final class Launched { var guards: [Bool] = [] }

    func rig() throws -> (BoxRig, Launched) {
        let rig = try BoxRig()
        let launched = Launched()
        rig.host.services.backend = { [unowned rig] _, options in
            launched.guards.append(options.guardDeletes)
            let cli = BoxCLI()
            rig.made.append(cli)
            return cli
        }
        return (rig, launched)
    }

    func connected(_ rig: BoxRig) async -> HostConnection {
        let connection = rig.connection()
        connection.retain()
        _ = await until { connection.isOnline }
        return connection
    }

    @Test func aHelperMadeFromThisMacIsGuardedOnTheBoxUntilTheOwnerTakesItOver() async throws {
        let (rig, launched) = try rig()
        defer { rig.finish() }
        let connection = await connected(rig)
        defer { connection.release() }
        let (chat, backend) = rig.chat(connection, id: nil)
        // Opened by another chat's agent, before it's on the box.
        chat.opener = Self.opener
        await chat.startOnce()
        let id = try #require(backend()?.chatId)
        let hc = try #require(rig.host.chat(id))
        #expect(hc.record.opener == Self.opener, "chat.new carried it")
        #expect(await until { launched.guards == [true] }, "its CLI started guarded: \(launched.guards)")

        // The owner's own message takes it over: the box's guard goes, on the running CLI too.
        chat.opener = nil
        #expect(await until { hc.record.opener == nil && rig.cli.calls.contains("guard false") })
        #expect(chat.opener == nil, "the box's meta saying none changes nothing here")
        chat.close()
    }

    @Test func anOpenerChangedElsewhereReachesThisTab() async throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        let connection = await connected(rig)
        defer { connection.release() }
        let (chat, backend) = rig.chat(connection, id: nil)
        await chat.startOnce()
        let id = try #require(backend()?.chatId)
        #expect(await until { rig.host.chat(id)?.cliRunning == true })

        // Another Mac's tab on the same chat (its agent opened it there, a box's own did): this tab takes it.
        let grant = try GrantStore(rig.host.paths.grants).allow("other-mac", control: .full, socket: rig.host.paths.socket)
        let path = rig.host.paths.socket.path
        let other = HostConnection(alias: "local", cache: HostCache(alias: "local", root: rig.root.appendingPathComponent("cache-2"))) {
            DaemonTransport(path: path, grant: grant)
        }
        other.retain()
        defer { other.release() }
        #expect(await until { other.isOnline })
        let (there, _) = rig.chat(other, id: id)
        await there.startOnce()
        there.opener = Self.opener
        #expect(await until { chat.opener == Self.opener })
        #expect(rig.host.chat(id)?.record.opener == Self.opener)
        // Taken over there: let go here.
        there.opener = nil
        #expect(await until { chat.opener == nil })
        there.close()
        chat.close()
    }

    /// A box chat a Mac kept an opener for before the box kept them (or while it was away):
    /// the box has none, so this Mac says its own.
    @Test func aBoxWithoutTheOpenerIsToldThisMacs() async throws {
        let (rig, launched) = try rig()
        defer { rig.finish() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let connection = await connected(rig)
        defer { connection.release() }
        let (chat, _) = rig.chat(connection, id: hc.id)
        chat.opener = Self.opener
        await chat.startOnce()
        #expect(await until { hc.record.opener == Self.opener })
        // Its CLI guarded: from its start, or at once if it was up before the opener came.
        #expect(await until { rig.made.last?.calls.contains("guard true") == true || launched.guards.last == true })
        // The box's meta saying it back changes nothing here.
        #expect(chat.opener == Self.opener)
        chat.close()
    }
}
