import Foundation
import HostClient
import KoreCore
@testable import KoreHost
import LinkProtocol
import Testing

@testable import src

@Suite("A box chat's tier: the box writes it, the Mac shows it", .serialized)
@MainActor
struct BoxTierWriterTests {
    @Test func aMacTakesTheBoxsTierAndSaysOnlyItsOwnChange() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let connection = rig.connection()
        connection.retain()
        defer { connection.release() }
        #expect(await until { connection.isOnline })
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        _ = rig.host.apply(.control(.chatSetArsenal, ControlArgs(chatId: hc.id, tier: "own")), id: "p1", control: .full) { _ in }
        #expect(hc.record.arsenal == "own")

        var mine: String? = "drive"
        let link = LinkChatBackend(connection: connection, provider: .claude, folder: rig.folder.path, chatId: hc.id)
        link.arsenal = { mine }
        link.onArsenal = { mine = $0 }
        try await link.start()
        #expect(await until { mine == "own" })
        #expect(hc.record.arsenal == "own")

        mine = "drive"
        link.sayArsenal("drive")
        #expect(await until { hc.record.arsenal == "drive" })

        _ = rig.host.apply(.control(.arsenalStopAll, ControlArgs()), id: "p2", control: .full) { _ in }
        #expect(await until { mine == nil })
        #expect(hc.record.arsenal == nil)
        await link.close()
    }

    @Test func whatTheMacOwesIsSaidOnTheVersionItSaw() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let drop = DropLink()
        let connection = drop.connection(rig)
        connection.backoff = [.milliseconds(20)]
        connection.retain()
        defer { connection.release() }
        #expect(await until { connection.isOnline })
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        #expect(rig.host.tierSaid("own", until: nil, rev: hc.record.arsenalRev ?? 0, hc) == nil)
        var mine: String? = "own"
        let link = LinkChatBackend(connection: connection, provider: .claude, folder: rig.folder.path, chatId: hc.id)
        link.arsenal = { mine }
        link.onArsenal = { mine = $0 }
        try await link.start()
        #expect(await until { connection.chats[hc.id]?.arsenal == "own" })

        drop.stays = true
        drop.end()
        #expect(await until { !connection.isOnline })
        mine = "drive"
        link.sayArsenal("drive")
        rig.host.arsenalSaid("watch", hc)
        drop.stays = false
        connection.retry()
        #expect(await until { connection.isOnline && mine == "watch" })
        #expect(hc.record.arsenal == "watch")

        let write = HostChat.write
        defer { HostChat.write = write }
        let failing = SaveFails()
        HostChat.write = { data, url in
            if failing.on, url.path.contains(hc.id) { throw CocoaError(.fileWriteNoPermission) }
            try write(data, url)
        }
        mine = nil
        link.sayArsenal(nil)
        #expect(await until { hc.lowerHeld != nil && hc.record.arsenal == nil })
        try await Task.sleep(for: .milliseconds(50))
        failing.on = false
        hc.reshape { $0.arsenal = "watch" }
        drop.end()
        #expect(await until { connection.isOnline && hc.record.arsenal == nil && hc.lowerHeld == nil })
        await link.close()
    }
}

final class SaveFails: @unchecked Sendable {
    var on = true
}
