import Foundation
import Testing

@testable import KoreCore
@testable import KoreModel
@testable import src

/// The window model without UI (`KoreModel`, replica S3a): a folder's History and a window's tab
/// groups, on their own as kore-host holds them, by tab ids.
@MainActor
struct KoreModelTests {
    private static func row(_ id: String, _ agent: SessionSummary.Agent = .claude, at seconds: TimeInterval, title: String = "t") -> SessionSummary {
        SessionSummary(id: id, agent: agent, title: title, updated: Date(timeIntervalSince1970: seconds))
    }

    /// A history over scripted lists only (no CLI's own store read).
    private static func history(_ lists: @escaping (String) -> [SessionSummary], earlier: [URL] = []) -> FolderHistory {
        let folder = URL(fileURLWithPath: "/tmp/kore-model-\(UUID().uuidString)")
        return FolderHistory(place: { (folder, earlier) }, scripted: { { cli, path in (own: false, extra: path == folder ? lists(cli) : []) } })
    }

    @Test func aReadMergesTheCLIsNewestFirstAndSettlesOnce() async {
        var firsts: [Set<String>] = []
        let history = Self.history { cli in cli == "claude" ? [Self.row("a", at: 10), Self.row("c", at: 30)] : [Self.row("b", .codex, at: 20)] }
        history.firstLists = { firsts.append($0) }
        #expect(!history.loaded)
        await history.refresh()
        #expect(history.chats.map(\.id) == ["c", "b", "a"])
        #expect(history.loaded && !history.reading)
        await history.refresh()
        #expect(firsts == [["claude", "codex"]], "only the first read settles the restored tabs")
    }

    @Test func askedDuringAReadItReadsOnceMoreAfter() async {
        var reads = 0
        let history = Self.history { cli in
            if cli == "claude" { reads += 1 }
            return [Self.row("r\(reads)", at: TimeInterval(reads))]
        }
        final class Hold: @unchecked Sendable { var on = true }
        let hold = Hold()
        history.afterRead = { while hold.on { await Task.yield() } }
        let first = Task { await history.refresh() }
        while !history.reading { await Task.yield() }
        let second = Task { await history.refresh() }
        let third = Task { await history.refresh() }
        for _ in 0..<200 { await Task.yield() }
        hold.on = false
        await first.value
        await second.value
        await third.value
        #expect(reads == 2, "two asks during a read make one more read, not two")
        #expect(!history.reading)
    }

    @Test func aBoxWindowsListIsTheBoxs() async {
        let box = [Self.row("x", at: 1)]
        let history = FolderHistory(place: { (URL(fileURLWithPath: "/nowhere"), []) }, boxList: { box })
        await history.refresh()
        #expect(history.chats == box && history.loaded)
    }

    @Test func rowsChangeAsTheWindowSays() async {
        let history = Self.history { cli in cli == "claude" ? [Self.row("a", at: 1, title: "old")] : [] }
        await history.refresh()
        history.retitle("a", to: "new")
        history.setArchived("a", true)
        #expect(history.chats.first?.title == "new" && history.chats.first?.archived == true)
        history.addFirst(Self.row("f", at: 0))
        history.addFirst(Self.row("f", at: 5))
        #expect(history.chats.map(\.id) == ["f", "a"])
        history.remove("f")
        #expect(history.chats.map(\.id) == ["a"])
        let titled = FolderHistory.titled(history.chats, names: ["a": "tab's name"])
        #expect(titled.first?.title == "tab's name" && titled.first?.archived == true)
    }

    @Test func groupsPlaceTabsByIdAndStayWhole() {
        let t = (0..<6).map { _ in UUID() }
        var groups = TabGroups()
        // Resting 3 on 1: grouped, 3 right after 1.
        let (order, g, made) = groups.group(t[3], onto: t[1], order: t)
        #expect(made == g && order == [t[0], t[1], t[3], t[2], t[4], t[5]])
        groups.normalize(order: order)
        // A new tab from inside the group goes past its end; between two of its tabs too.
        #expect(groups.newTabIndex(0, from: t[1], order: order) == 3)
        #expect(groups.newTabIndex(2, from: nil, order: order) == 3)
        // Added after the group's last tab.
        let added = groups.add(t[5], to: g, order: order)!
        #expect(added == [t[0], t[1], t[3], t[5], t[2], t[4]])
        groups.normalize(order: added)
        #expect(groups.add(t[5], to: g, order: added) == nil)
        // The middle one out, to just past the group's end.
        let out = groups.takeOut(t[3], order: added)
        #expect(out.left && out.order == [t[0], t[1], t[5], t[3], t[2], t[4]])
        groups.normalize(order: out.order!)
        // Dropped inside the group's run without a group: past the run, in none.
        let moved = groups.move(t[4], to: 2, group: nil, order: out.order!)!
        #expect(moved == [t[0], t[1], t[5], t[4], t[3], t[2]] && groups.member[t[4]] == nil)
        groups.normalize(order: moved)
        // The group's chip dragged to the end.
        #expect(groups.moving(g, to: 9, order: moved) == [t[0], t[4], t[3], t[2], t[1], t[5]])
        groups.rename(g, to: "work")
        groups.recolor(g, .rose)
        #expect(groups.group(g)?.name == "work" && groups.group(g)?.color == .rose && groups.group(g)?.madeBy == nil)
    }

    @Test func keysPickAlongTheStripByIds() {
        let ids = (0..<4).map { _ in UUID() }
        #expect(TabSelection.adjacent(1, from: ids[3], in: ids) == ids[0], "round from the last to the first")
        #expect(TabSelection.adjacent(-1, from: ids[0], in: ids) == ids[3])
        #expect(TabSelection.adjacent(1, from: UUID(), in: ids) == nil, "not on the strip: nothing")
        #expect(TabSelection.numbered(2, in: ids) == ids[1] && TabSelection.numbered(9, in: ids) == ids[3])
        #expect(TabSelection.numbered(6, in: ids) == nil)
    }

    @Test func anAgentsTabSettlesPastWhatItOpenedThere() {
        let (caller, made, helper, other, mine) = (UUID(), UUID(), UUID(), UUID(), UUID())
        var groups = TabGroups()
        let group = TabGroup(name: "Work", color: groups.nextColor(), madeBy: "lead")
        groups.add(group)
        groups.set(made, to: group.id)
        let rest = [caller, made, helper, other, mine]
        let at = groups.settleIndex(after: caller, rest: rest, madeByCaller: { $0 == "lead" }, helper: { $0 == helper })
        #expect(at == 3, "past its group whole and its helper, before a tab it didn't open")
        #expect(groups.settleIndex(after: UUID(), rest: rest, madeByCaller: { _ in true }, helper: { _ in true }) == nil)
    }

    @Test func savedTabsReadAsTheyWereWritten() throws {
        // As an older Kore wrote them: no group, reminder, opener or work.
        let old = #"{"tabs":[{"provider":"claude","session":"s1","title":"t"},{"file":"/a.txt"}],"active":1,"closed":[{"id":"5E550001-0000-4000-8000-000000000000","tab":{"provider":"codex"},"index":0}]}"#
        let saved = try JSONDecoder().decode(SavedTabs.self, from: Data(old.utf8))
        #expect(saved.tabs == [SavedTabs.Tab(provider: "claude", session: "s1", title: "t"), SavedTabs.Tab(file: "/a.txt")])
        #expect(saved.active == 1 && saved.closed?.first?.tab.provider == "codex" && saved.closed?.first?.batch == nil)
        #expect(try JSONDecoder().decode(SavedTabs.self, from: JSONEncoder().encode(saved)) == saved)
    }

    @Test func draftsPastTheLimitGoUnlessATabHoldsThem() {
        var drafts: [String: ChatDraft] = [:]
        for n in 0..<(SavedTabs.draftLimit + 3) { drafts[SavedTabs.draftKey("claude", String(format: "s%03d", n))] = ChatDraft(provider: "claude", folder: URL(fileURLWithPath: "/f"), text: "d") }
        SavedTabs.trim(&drafts, protected: [SavedTabs.draftKey("claude", "s000")])
        #expect(drafts.count == SavedTabs.draftLimit)
        #expect(drafts[SavedTabs.draftKey("claude", "s000")] != nil && drafts[SavedTabs.draftKey("claude", "s001")] == nil)
    }

    @Test func aBoxsOpenersKeepItsOpenChats() {
        let defaults = UserDefaults(suiteName: "kore-model-\(UUID().uuidString)")!
        let most = KeptOpeners.most
        KeptOpeners.most = 2
        defer { KeptOpeners.most = most }
        for id in ["a", "b", "c"] { KeptOpeners.keep(ArsenalOpener(by: "lead", turn: "t"), id: id, alias: "box", open: { $0 == "a" }, defaults: defaults) }
        #expect(KeptOpeners.all("box", defaults: defaults).map(\.id) == ["a", "c"], "the oldest closed one went, never the open one")
    }
}

