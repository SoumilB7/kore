import Foundation
import KoreCore
import Testing

@testable import KoreUI
@testable import src

extension HostOverrideTests {
@MainActor
@Suite("arsenal open of a chat on a board")
struct ArsenalOpenBoardTests {
    @Test(arguments: [0, 1])
    func aPastChatAlreadyOnABoardShowsItsTileAndMakesNoSecondChat(_ index: Int) async throws {
        let provider: ProviderDescriptor = index == 0 ? .claude : .codex
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("arsenal-board-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = SessionSummary(id: UUID().uuidString.lowercased(), agent: provider.historyAgent, title: "On a board", updated: .now)
        StorylineSeams.sessions = { cli, _ in (own: false, extra: cli == provider.id ? [session] : []) }
        defer { StorylineSeams.sessions = nil }
        let window = Workspace(folder: folder, restore: false)
        defer { window.closeAll() }
        await window.refresh()
        window.open(session)
        let tab = window.activeTab
        let chat = try #require(tab.chat)
        window.newBoard()
        let boardTab = window.activeTab
        let board = try #require(boardTab.board)
        window.attach(tab, to: boardTab)
        board.focus(nil)
        window.newTab()
        let count = window.tabs.count
        let result = await window.arsenalOpen(session: session.id, under: nil)
        guard case .success(let (opened, new)) = result else {
            Issue.record("not opened: \(result)")
            return
        }
        #expect(opened === chat && !new && window.tabs.count == count)
        #expect(window.activeTab === boardTab && board.focused == board.tile(of: chat))
    }
}
}
