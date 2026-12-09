import Foundation
import HostClient
import KoreCore
@testable import KoreHost
import LinkProtocol
import Testing

@testable import src

/// 0.3.14: a report the box keeps for one of its chats while that chat's Arsenal is off shows on
/// the Mac's tab of it (`ChatMeta.reportsHeld`), until its Arsenal is on and the report goes.
@Suite("A box chat's held reports on the Mac", .serialized)
@MainActor
struct BoxReportsHeldTests {
    @Test func aReportHeldOnTheBoxShowsOnTheMacUntilItGoes() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let connection = rig.connection()
        connection.retain()
        defer { connection.release() }
        #expect(await until { connection.isOnline })
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        var held: Bool?
        let link = LinkChatBackend(connection: connection, provider: .claude, folder: rig.folder.path, chatId: hc.id)
        link.onReportsHeld = { held = $0 }
        try await link.start()
        #expect(await until { held == false })

        // Its Arsenal off: the box keeps the report, the Mac's tab shows it.
        rig.host.reportHeld(hc.id, MessageSender(kind: .report, key: "chats", name: "Chats", short: "ebf51ea0", outcome: .endedTurn))
        #expect(await until { held == true })
        #expect(hc.chat?.pendingReports.count == 1)

        // On again: it goes, the dot with it.
        _ = rig.host.apply(.control(.chatSetArsenal, ControlArgs(chatId: hc.id, tier: "own")), id: "p1", control: .full) { _ in }
        #expect(await until { held == false })
        await link.close()
    }
}
