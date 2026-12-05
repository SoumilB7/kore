import Foundation
@testable import src
import Testing

@testable import KoreUI

/// ⌘F over what isn't loaded (the owner, 2026-12-04): the history not held is searched a page at a
/// time, its matches counted in order with the held ones; typing reads nothing in; going to one
/// reads in only its page, right above what's held or as the section over a gap row, one section
/// at a time; the gap fills from its newest and closes onto the section; counts stay in step.
@MainActor
@Suite("Transcript find over unloaded history", .serialized)
struct TranscriptFindHistoryTests {
    init() { TranscriptFind.settle = .zero }

    /// A chat's history: `total` turns, the newest `held` in the store, the rest read a page at a
    /// time by "c<n>" cursors (the turns before n), as a backend's `history` reads them.
    @MainActor final class History {
        let total: Int
        let zebras: Set<Int>
        /// Turns before this aren't held.
        var base: Int
        var reads = 0

        init(total: Int, held: Int, zebras: Set<Int>) {
            self.total = total
            self.zebras = zebras
            base = total - held
        }

        func turn(_ n: Int) -> [ChatEvent] {
            [
                .userMessage(text: "message \(n)", attachments: [], id: "u\(n)"), .turnStarted("t\(n)", origin: .user, at: Date()),
                .text("a\(n)", .answer, zebras.contains(n) ? "turn \(n) saw a zebra" : "answer \(n)"), .finalAnswer("a\(n)"),
                .turnFinished("t\(n)", .completed, duration: .seconds(1)),
            ]
        }

        func page(before cursor: String?, turns: Int) -> HistoryPage? {
            let end = cursor.flatMap { Int($0.dropFirst()) } ?? base
            guard end > 0 else { return nil }
            reads += 1
            let start = max(end - turns, 0)
            return HistoryPage(events: (start..<end).flatMap(turn), earlier: start > 0 ? "c\(start)" : nil)
        }

        func store() -> TranscriptStore {
            let store = TranscriptStore()
            store.apply(.replayed((base..<total).flatMap(turn)))
            store.earlierHistory(true)
            store.drawNow()
            store.findHistory = { [unowned self] before, turns in page(before: before, turns: turns) }
            store.findHeldFrom = { [unowned self] earlier in base = Int(earlier.dropFirst()) ?? base }
            return store
        }
    }

    private func settle(_ find: TranscriptFind) async {
        for _ in 0..<20000 where find.searching || find.historySearching { await Task.yield() }
        #expect(!find.searching && !find.historySearching)
    }

    private func until(_ what: @autoclosure () -> Bool) async {
        for _ in 0..<20000 where !what() { await Task.yield() }
    }

    private func current(_ store: TranscriptStore) -> String? {
        store.find.currentHit.flatMap { hit in store.entries.first { $0.id == hit.entry }?.text }
    }

    /// 60 turns, 15 held: matches in turns 5, 25 and 42 aren't loaded, 50 is. Typing counts all
    /// four and goes to the held one, reading nothing in.
    @Test func countsWhatIsntLoadedAndTypingReadsNothingIn() async {
        let history = History(total: 60, held: 15, zebras: [5, 25, 42, 50])
        let store = history.store()
        let find = store.find
        find.open()
        find.query = "zebra"
        await settle(find)
        #expect(find.countLabel == "4 of 4", "\(find.countLabel)")
        #expect(current(store) == "turn 50 saw a zebra")
        #expect(store.userTurns == 15 && store.findSection == nil)
        // A page read once isn't read again for the next query.
        let reads = history.reads
        find.query = "saw"
        await settle(find)
        #expect(history.reads == reads && find.countLabel == "4 of 4")
    }

    /// ⇧⌘G up: the page right above what's held comes in on top (no gap); further up, only its
    /// page as the section over a gap row; another one replaces it; ⌘G back down. The count and
    /// the matches' order never change.
    @Test func goingThereReadsInOnlyItsPage() async {
        let history = History(total: 60, held: 15, zebras: [5, 22, 42, 50])
        let store = history.store()
        let find = store.find
        find.open()
        find.query = "zebra"
        await settle(find)

        find.previous()
        await until(current(store) == "turn 42 saw a zebra")
        await settle(find)
        #expect(find.countLabel == "3 of 4" && store.findSection == nil && store.userTurns == 25)

        find.previous()
        await until(current(store) == "turn 22 saw a zebra")
        await settle(find)
        // Turns 15…24 as the section; 25…34 not loaded under it.
        #expect(find.countLabel == "2 of 4", "\(find.countLabel)")
        #expect(store.findSection?.turns == 10 && store.userTurns == 35)
        #expect(store.findGapIndex.map { store.entries[$0].text } == "10 turns not loaded")

        find.previous()
        await until(current(store) == "turn 5 saw a zebra")
        await settle(find)
        #expect(find.countLabel == "1 of 4" && store.findSection?.turns == 20 && store.userTurns == 35)

        find.next()
        await until(current(store) == "turn 22 saw a zebra")
        #expect(find.countLabel == "2 of 4" && store.userTurns == 35)
        find.next()
        #expect(current(store) == "turn 42 saw a zebra" && find.countLabel == "3 of 4")
        find.next()
        #expect(current(store) == "turn 50 saw a zebra" && find.countLabel == "4 of 4")
    }

    /// The gap row's Load: its newest turns under it, then, as the next page is the section's,
    /// one stretch again, read on from above the section.
    @Test func theGapFillsFromItsNewestAndCloses() async {
        let history = History(total: 60, held: 15, zebras: [22])
        let store = history.store()
        let find = store.find
        find.open()
        find.query = "zebra"
        await settle(find)
        find.next()
        await until(store.findSection != nil)
        // Turns 15…24 as the section; 25…44 not loaded.
        #expect(store.findSection?.turns == 20 && store.userTurns == 25)
        await store.loadGap()
        #expect(store.findSection?.turns == 10 && store.userTurns == 35 && history.base == 35)
        await store.loadGap()
        #expect(store.findSection == nil && store.findGapIndex == nil && store.userTurns == 45)
        #expect(history.base == 15 && store.earlierAvailable)
        // In order, no row twice.
        let turns = store.entries.filter { $0.kind == .user }.map(\.text)
        #expect(turns == (15..<60).map { "message \($0)" })
    }

    /// The section leaves as unloaded turns do, the end held as before; a chat that holds all of
    /// its history reads nothing.
    @Test func theSectionLeavesAndAWholeChatReadsNothing() async {
        let history = History(total: 60, held: 15, zebras: [12])
        let store = history.store()
        let find = store.find
        find.open()
        find.query = "zebra"
        await settle(find)
        find.next()
        await until(store.findSection != nil)
        store.dropSection()
        #expect(store.findSection == nil && store.userTurns == 15 && store.earlierAvailable)
        let turns = store.entries.filter { $0.kind == .user }.map(\.text)
        #expect(turns == (45..<60).map { "message \($0)" })

        let whole = History(total: 10, held: 10, zebras: [3])
        let held = TranscriptStore()
        held.apply(.replayed((0..<10).flatMap(whole.turn)))
        held.drawNow()
        held.findHistory = { before, turns in whole.page(before: before, turns: turns) }
        held.find.open()
        held.find.query = "zebra"
        await settle(held.find)
        #expect(held.find.countLabel == "1 of 1" && whole.reads == 0)
    }
}
