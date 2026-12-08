import Foundation
import HostClient
import KoreCore
@testable import KoreHost
import LinkProtocol
import Testing

@testable import src

/// 0.3.13 (SYNTHESIS F1/S1, T1): a box chat's tier has one writer, the box. A Mac shows the box's
/// word over what it remembers, and says only a change made on it, on the version it saw.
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

        // This Mac remembers Drive: it takes the box's Own, and says nothing back.
        var mine: String? = "drive"
        let link = LinkChatBackend(connection: connection, provider: .claude, folder: rig.folder.path, chatId: hc.id)
        link.arsenal = { mine }
        link.onArsenal = { mine = $0 }
        try await link.start()
        #expect(await until { mine == "own" })
        #expect(hc.record.arsenal == "own")

        // A change made on this Mac: said on the version it saw, and kept.
        mine = "drive"
        link.sayArsenal("drive")
        #expect(await until { hc.record.arsenal == "drive" })

        // Stop all on the box: this Mac shows it, and never says Drive again by itself.
        _ = rig.host.apply(.control(.arsenalStopAll, ControlArgs()), id: "p2", control: .full) { _ in }
        #expect(await until { mine == nil })
        #expect(hc.record.arsenal == nil)
        await link.close()
    }

    /// A raise made here while the box was away goes, once it's back, on the version this Mac saw
    /// when it was made: the box lowering it meanwhile stands. A lower the box couldn't save (M3)
    /// is owed, and said again when the link comes back.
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

        // Away: Drive here; Watch on the box meanwhile (a phone's lower). Back: Watch stands.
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

        // A lower the box can't save: answered busy, owed; the box restarts without it (its
        // memory back to Watch), and the link coming back says it again.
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
        // Its answer reaches this Mac before the link goes.
        try await Task.sleep(for: .milliseconds(50))
        failing.on = false
        hc.reshape { $0.arsenal = "watch" }
        drop.end()
        #expect(await until { connection.isOnline && hc.record.arsenal == nil && hc.lowerHeld == nil })
        await link.close()
    }
}

/// Whether a test's saves fail now (read by the write seam, set by the test).
final class SaveFails: @unchecked Sendable {
    var on = true
}
