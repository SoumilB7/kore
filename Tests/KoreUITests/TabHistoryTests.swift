import Foundation
import KoreModel
import Testing

@testable import KoreUI
@testable import src

@MainActor
@Suite("Tab history", .serialized)
struct TabHistoryTests {
    @Test func aPushIsTheNewestOnceAndTheHistoryIsBounded() {
        var history = TabHistory()
        let a = UUID(), b = UUID()
        history.push(a)
        history.push(b)
        history.push(a)
        #expect(history.ids == [b, a])
        for _ in 0..<(TabHistory.limit + 5) { history.push(UUID()) }
        #expect(history.ids.count == TabHistory.limit && !history.ids.contains(a))
    }

    @Test func theSelectedTabClosingLeavesTheOneBeforeIt() {
        var history = TabHistory()
        let a = UUID(), b = UUID(), f = UUID()
        for id in [a, b, f] { history.push(id) }
        history.prune(open: [a, b], selected: f)
        #expect(history.ids == [a, b] && history.previous(closing: f) == b)
    }

    @Test func anotherTabClosingBreaksTheChainThere() {
        var history = TabHistory()
        let a = UUID(), b = UUID(), c = UUID(), f = UUID()
        for id in [a, b, c, f] { history.push(id) }
        history.prune(open: [a, c, f], selected: f)
        #expect(history.ids == [c, f])
        history.prune(open: [a, f], selected: f)
        #expect(history.ids == [f])
        history.prune(open: [a], selected: f)
        #expect(history.previous(closing: f) == nil)
    }

    @Test func nothingBeforeItIsNoAnswer() {
        var history = TabHistory()
        let a = UUID()
        #expect(history.previous(closing: a) == nil)
        history.push(a)
        #expect(history.previous(closing: a) == nil)
    }

    private func window() -> (Workspace, [ChatTab]) {
        let workspace = Workspace(folder: URL(fileURLWithPath: "/tmp/kore-tab-history"), restore: false)
        let tabs = (0..<4).map { n in
            let tab = ChatTab()
            if n < 3 { tab.chat = Chat(provider: .claude, folder: workspace.folder) }
            return tab
        }
        workspace.tabs = tabs
        workspace.select(tabs[0])
        return (workspace, tabs)
    }

    @Test func closingTheSelectedTabGoesBackToTheOneBefore() {
        let (w, t) = window()
        w.select(t[3])
        w.close(t[3], remember: false)
        #expect(w.activeTab === t[0])
    }

    @Test func closingAnotherTabChangesNothing() {
        let (w, t) = window()
        w.select(t[3])
        w.close(t[1], remember: false)
        #expect(w.activeTab === t[3])
        w.close(t[3], remember: false)
        #expect(w.activeTab === t[0])
    }

    @Test func theOneBeforeClosedMeanwhileFallsBackToTheNeighbour() {
        let (w, t) = window()
        w.select(t[3])
        w.close(t[0], remember: false)
        w.close(t[3], remember: false)
        #expect(w.activeTab === t[2])
    }

    @Test func twoClosesGoBackTwice() {
        let (w, t) = window()
        w.select(t[1])
        w.select(t[3])
        w.close(t[3], remember: false)
        #expect(w.activeTab === t[1])
        w.close(t[1], remember: false)
        #expect(w.activeTab === t[0])
    }

    @Test func oneFoldedAwayIsNeverUnfoldedForIt() throws {
        let (w, t) = window()
        let group = w.newGroup(with: t[0])
        w.select(t[3])
        w.toggleFold(group)
        #expect(w.tabGroups.group(group)?.folded == true)
        w.close(t[3], remember: false)
        #expect(w.activeTab !== t[0] && w.tabGroups.group(group)?.folded == true)
        #expect(w.activeTab === t[2])
    }
}
