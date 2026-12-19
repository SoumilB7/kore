import Foundation
import KoreCore
import Testing
import src

@testable import KoreUI

@MainActor
struct NeedsYouTests {
    static func card(_ id: String, questions: [Approval.Question] = [], plan: String? = nil, agent: AgentID = .main, signIn: Bool = false) -> Approval {
        var made = Approval(id: id, title: "Run ls", detail: nil, body: "ls", canAlwaysAllow: false, questions: questions, plan: plan, agent: agent)
        made.signIn = signIn
        return made
    }

    @Test func eachCardSaysWhatItWaitsFor() {
        let question = Approval.Question(id: "q", text: "Which?", options: [.init(label: "A", description: "")])
        let asks: [(Approval, CardAsk, String)] = [
            (Self.card("run"), .permission, "Asks to go ahead"),
            (Self.card("ask", questions: [question]), .question, "Has a question"),
            (Self.card("plan", plan: "1. Do it."), .plan, "Has a plan to approve"),
            (Self.card("login", signIn: true), .signIn, "Needs a sign-in on the Mac"),
        ]
        for (approval, ask, line) in asks {
            let approvals = ApprovalsStore()
            approvals.apply(.approvalRequested(approval))
            #expect(approvals.ask == ask && NeedsYou.line(ask) == line, "\(approval.id)")
        }
        #expect(NeedsYou.line(.planReady) == "Plan ready to build")
    }

    @Test func aPlanReadyWaitsTooAndTheFirstCardSpeaks() {
        let approvals = ApprovalsStore()
        #expect(approvals.ask == nil)
        approvals.apply(.planReady)
        #expect(approvals.ask == .planReady)
        approvals.apply(.approvalRequested(Self.card("plan", plan: "1. Do it.")))
        approvals.apply(.approvalRequested(Self.card("run")))
        #expect(approvals.ask == .plan)
        approvals.remove("plan")
        #expect(approvals.ask == .permission)
        approvals.remove("run")
        #expect(approvals.ask == .planReady)
        approvals.apply(.exited(status: 0))
        #expect(approvals.ask == nil)
    }

    static func workspace() -> Workspace {
        Workspace(folder: FileManager.default.temporaryDirectory.appendingPathComponent("needsyou-\(UUID().uuidString.prefix(8))"), restore: false)
    }

    @Test func historyFindsAChatOnABoardAndOpensItsTileNotASecondCopy() throws {
        let workspace = Self.workspace()
        defer { workspace.closeAll() }
        let session = SessionSummary(id: "ny-board-\(UUID().uuidString.prefix(6))", agent: .claude, title: "On a board", updated: .now)
        workspace.open(session)
        let tab = workspace.activeTab
        let chat = try #require(tab.chat)
        workspace.newBoard()
        let boardTab = workspace.activeTab
        let board = try #require(boardTab.board)
        workspace.attach(tab, to: boardTab)
        board.focus(nil)
        workspace.newTab()
        let count = workspace.tabs.count
        #expect(workspace.openChat(session) === chat)
        chat.approvals.apply(.approvalRequested(Self.card("run")))
        #expect(workspace.openChat(session)?.needsYou == .permission)
        workspace.open(session)
        #expect(workspace.tabs.count == count && workspace.activeTab === boardTab && board.focused == board.tile(of: chat))
    }

    @Test func aFoldedGroupCountsWaitingBoardTilesAndHelpersOncePerChat() throws {
        let workspace = Self.workspace()
        defer { workspace.closeAll() }
        workspace.open(SessionSummary(id: "ny-tile-\(UUID().uuidString.prefix(6))", agent: .claude, title: "Tile", updated: .now))
        let tile = workspace.activeTab
        let onBoard = try #require(tile.chat)
        workspace.newBoard()
        let boardTab = workspace.activeTab
        workspace.attach(tile, to: boardTab)
        #expect(NeedsYou.ask(boardTab) == nil && NeedsYou.waiting([boardTab]).isEmpty)
        onBoard.approvals.apply(.approvalRequested(Self.card("tile")))
        #expect(NeedsYou.ask(boardTab) == .permission && NeedsYou.waiting([boardTab]).count == 1)

        workspace.open(SessionSummary(id: "ny-main-\(UUID().uuidString.prefix(6))", agent: .claude, title: "Main", updated: .now))
        let main = workspace.activeTab
        let parent = try #require(main.chat)
        workspace.openAgent("helper", of: parent)
        let helper = workspace.activeTab
        #expect(helper.agent == "helper" && NeedsYou.waiting([helper]).isEmpty)
        parent.approvals.apply(.approvalRequested(Self.card("sub", agent: .sub("helper"))))
        #expect(NeedsYou.ask(helper) == .permission && NeedsYou.waiting([helper]).count == 1)
        #expect(NeedsYou.waiting([boardTab, main, helper]).count == 2)
    }

    @Test func backToChatFromAHelperShowsTheParentOnItsBoard() throws {
        let workspace = Self.workspace()
        defer { workspace.closeAll() }
        workspace.open(SessionSummary(id: "ny-back-\(UUID().uuidString.prefix(6))", agent: .claude, title: "Parent", updated: .now))
        let tab = workspace.activeTab
        let chat = try #require(tab.chat)
        workspace.newBoard()
        let boardTab = workspace.activeTab
        let board = try #require(boardTab.board)
        workspace.attach(tab, to: boardTab)
        board.focus(nil)
        workspace.openAgent("helper", of: chat)
        #expect(workspace.activeTab.agent == "helper")
        workspace.reveal(chat)
        #expect(workspace.activeTab === boardTab && board.focused == board.tile(of: chat))
    }

    @Test func aSubAgentsTabWaitsOnlyOnItsOwnCards() {
        let approvals = ApprovalsStore()
        approvals.apply(.approvalRequested(Self.card("main")))
        #expect(approvals.ask(agent: "helper") == nil)
        approvals.apply(.approvalRequested(Self.card("sub", agent: .sub("helper"))))
        #expect(approvals.ask(agent: "helper") == .permission && approvals.ask(agent: "other") == nil && approvals.ask == .permission)
    }
}
