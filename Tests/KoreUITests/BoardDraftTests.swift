import Foundation
@testable import src
import Testing

@testable import KoreUI

@MainActor
@Suite("a board tile's draft", .serialized)
struct BoardDraftTests {
    @MainActor final class Heard {
        var drafts = 0
    }

    @Test(arguments: ["claude", "codex"])
    func aChatMovedOntoABoardStillSharesItsDraft(cli: String) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("board-draft-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace(folder: folder, restore: false)
        defer { workspace.closeAll() }
        let chat = Chat(provider: try #require(Registry.provider(cli)), folder: folder)
        workspace.tabs[0].chat = chat
        let tab = workspace.tabs[0]
        workspace.newBoard()
        let board = try #require(workspace.boardTabs.first)
        workspace.attach(tab, to: board)
        #expect(board.board?.chats.values.contains { $0 === chat } == true)
        let heard = Heard()
        let was = (LinkTaps.on, LinkTaps.draft)
        LinkTaps.on = true
        LinkTaps.draft = { if $0 === chat { heard.drafts += 1 } }
        defer { (LinkTaps.on, LinkTaps.draft) = was }
        chat.draft = "typed on the tile"
        #expect(heard.drafts > 0)
    }
}
