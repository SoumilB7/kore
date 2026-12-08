import Foundation
import HostClient
import KoreCore
import KoreHost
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
}
