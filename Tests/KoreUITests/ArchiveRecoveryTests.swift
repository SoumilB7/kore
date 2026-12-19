import Foundation
import KoreCore
import Testing

@testable import KoreUI
@testable import src

@MainActor
@Suite("History lists and archive keep recovery", .serialized)
struct ArchiveRecoveryTests {
    private func window(_ cli: String, listing: @escaping () -> [SessionSummary]) -> (Workspace, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("archive-recovery-\(UUID().uuidString.prefix(8))", isDirectory: true)
        StorylineSeams.sessions = { id, _ in (own: false, extra: id == cli ? listing() : []) }
        return (Workspace(folder: folder, restore: false), folder)
    }

    private func closedWithDraft(_ workspace: Workspace, _ cli: String, _ session: String) throws {
        let provider = try #require(Registry.provider(cli))
        workspace.open(SessionSummary(id: session, agent: provider.historyAgent, title: "Repos", updated: .now))
        let tab = try #require(workspace.tabs.first { $0.chat?.status.sessionId == session })
        tab.chat?.draft = "half a thought"
        workspace.close(tab)
        #expect(workspace.canReopenClosedTab)
    }

    @Test(arguments: ["claude", "codex"])
    func aListWithoutTheChatKeepsItsClosedTabAndOnlyAnArchiveDropsIt(_ cli: String) async throws {
        defer { StorylineSeams.sessions = nil }
        let session = UUID().uuidString.lowercased()
        let (missing, _) = window(cli) { [] }
        defer { missing.closeAll() }
        try closedWithDraft(missing, cli, session)
        await missing.refresh()
        #expect(missing.canReopenClosedTab, "an empty or partial list isn't proof the chat is gone")
        missing.reopenClosedTab()
        #expect(missing.activeTab.chat?.draft == "half a thought")

        let provider = try #require(Registry.provider(cli))
        var gone = SessionSummary(id: session, agent: provider.historyAgent, title: "Repos", updated: .now)
        gone.archived = true
        let (archived, _) = window(cli) { [gone] }
        defer { archived.closeAll() }
        try closedWithDraft(archived, cli, session)
        await archived.refresh()
        #expect(!archived.canReopenClosedTab, "an archived chat's recovery goes")
    }

    @Test(arguments: ["claude", "codex"])
    func archivingAWorkingChatAsksFirstAndCancelKeepsItRunning(_ cli: String) async throws {
        defer { StorylineSeams.sessions = nil }
        let session = UUID().uuidString.lowercased()
        let provider = try #require(Registry.provider(cli))
        let row = SessionSummary(id: session, agent: provider.historyAgent, title: "Repos", updated: .now)
        let (workspace, _) = window(cli) { [row] }
        defer { workspace.closeAll() }
        var archivedCalls: [String] = []
        StorylineSeams.setArchived = { _, id, on in archivedCalls.append("\(id) \(on)") }
        defer { StorylineSeams.setArchived = nil }
        var asked: [String] = []
        var answer = false
        let ask = Workspace.archiveAsk
        Workspace.archiveAsk = { title in
            asked.append(title)
            return answer
        }
        defer { Workspace.archiveAsk = ask }
        await workspace.refresh()
        workspace.open(row)
        let chat = try #require(workspace.tabs.first { $0.chat?.status.sessionId == session }?.chat)
        chat.status.apply(.turnStarted("t1", origin: .user, at: .now))
        chat.draft = "next step"
        #expect(await workspace.archive(row) == false)
        #expect(asked == ["Repos"] && archivedCalls.isEmpty && !chat.closed, "Cancel leaves the turn running")
        answer = true
        #expect(await workspace.archive(row))
        #expect(asked.count == 2 && archivedCalls == ["\(session) true"] && chat.closed)
    }
}
