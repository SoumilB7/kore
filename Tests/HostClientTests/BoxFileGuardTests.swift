import Foundation
import HostClient
import KoreCore
import KoreHost
import LinkProtocol
import Testing

@testable import src

@Suite("box helper file guard", .serialized)
@MainActor
struct BoxFileGuardTests {
    static let opener = ArsenalOpener(by: "4F1C2A9E-77D0-4C51-9B1A-2E6F0B7C9D10", turn: "msg_01")

    final class Launched { var guards: [Bool] = [] }

    func rig() throws -> (BoxRig, Launched) {
        let rig = try BoxRig()
        let launched = Launched()
        rig.host.services.backend = { [unowned rig] _, options in
            launched.guards.append(options.guardFiles)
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
        chat.opener = Self.opener
        await chat.startOnce()
        let id = try #require(backend()?.chatId)
        let hc = try #require(rig.host.chat(id))
        #expect(hc.record.opener == Self.opener, "chat.new carried it")
        #expect(await until { launched.guards == [true] }, "its CLI started guarded: \(launched.guards)")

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
        there.opener = nil
        #expect(await until { chat.opener == nil })
        there.close()
        chat.close()
    }

    @Test func aMacsOldOpenerNeverComesBackOverTheBoxs() async throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let connection = await connected(rig)
        defer { connection.release() }
        let (chat, _) = rig.chat(connection, id: hc.id)
        chat.opener = Self.opener
        await chat.startOnce()
        #expect(await until { chat.opener == nil })
        #expect(hc.record.opener == nil)
        chat.close()
    }
}
