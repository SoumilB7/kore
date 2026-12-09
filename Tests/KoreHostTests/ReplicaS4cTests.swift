import Foundation
import KoreCore
import Synchronization
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14 S4c on the box (the replica plan's S4 row, §6, F12, F16, F18, D9, D10, D14): box
/// reminders, the drained held queue and box→box asks present but dormant (legacy stays the
/// writer); the switch's mode commit; a lost window list restored from its last good copy.
@Suite("replica S4c on the box", .serialized, .ownClock, .timeLimit(.minutes(1)))
@MainActor
struct ReplicaS4cTests {
    /// The box's wall clock and its timers, in hand.
    @MainActor
    final class Clock {
        var now = Date(timeIntervalSince1970: 1_900_000_000)
        var timers: [(at: Date, work: @MainActor () -> Void)] = []
        func move(_ seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
            let due = timers.filter { $0.at <= now }
            timers.removeAll { $0.at <= now }
            for timer in due { timer.work() }
        }
    }

    static func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    /// Journal lines naming `id`, as they come.
    final class Lines: Sendable {
        final class Kept: Sendable { let lines = Mutex<[String]>([]) }
        let kept: Kept
        let watch: UUID
        init(_ id: String) {
            let kept = Kept()
            self.kept = kept
            watch = HostJournal.watch { line in if line.contains(id) { kept.lines.withLock { $0.append(line) } } }
        }
        func count(_ prefix: String) -> Int { kept.lines.withLock { $0.filter { $0.hasPrefix(prefix) }.count } }
        deinit { HostJournal.unwatch(watch) }
    }

    final class Flag: Sendable {
        let on = Mutex(false)
        func set(_ value: Bool) { on.withLock { $0 = value } }
        var value: Bool { on.withLock { $0 } }
    }

    func clocked() -> (Clock, () -> Void) {
        let clock = Clock()
        let kept = (HostChat.now, HostChat.at)
        HostChat.now = { clock.now }
        HostChat.at = { date, work in clock.timers.append((date, work)) }
        return (clock, { (HostChat.now, HostChat.at) = kept })
    }

    /// Off before the switch: a slot a move or an import left fires nothing, arms no wait, and the
    /// box sets none; the switch's commit (a new generation) arms it, and it fires once.
    @Test func remindersStayDormantUntilTheSwitch() throws {
        let (clock, put) = clocked()
        defer { put() }
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let lines = Lines(hc.id)
        // As an import would leave it: the box's slot, its time come.
        hc.setReminderSlot(LinkReminder(at: Self.ms(clock.now) - 1000, note: "look", zone: "Asia/Kolkata"), gen: 1)
        try hc.saveRecord()
        rig.restart()
        try rig.host.start()
        let kept = try #require(rig.host.chat(hc.id))
        #expect(rig.host.layoutStore.authority.mode == .legacy && rig.host.boxReminders.waitsUntil == nil && clock.timers.isEmpty)
        #expect(kept.record.reminder?.firedAt == nil && lines.count("reminder") == 0)
        #expect(!rig.host.setReminder(kept, LinkReminder(at: Self.ms(clock.now) + 60_000)) && kept.record.reminderGen == 1)
        // A reminder a move brought (no slot of the box's) isn't shown either.
        let moved = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        moved.keepReminder(LinkReminder(at: Self.ms(clock.now) + 60_000))
        #expect(HostMeta.meta(moved).reminder == nil)

        let generation = rig.host.layoutStore.authority.generation
        rig.host.layoutStore.commit(.active)
        #expect(rig.host.layoutStore.authority.generation == generation + 1)
        #expect(kept.record.reminder?.firedAt == Self.ms(clock.now) && lines.count("reminder fired") == 1)
        #expect(HostMeta.meta(kept).reminder?.firedAt != nil && HostMeta.meta(moved).reminder == nil)
        // Kept: the next start reads it active.
        rig.restart()
        try rig.host.start()
        #expect(rig.host.layoutStore.authority.mode == .active && rig.host.layoutStore.authority.generation == generation + 1)
        #expect(lines.count("reminder fired") == 1)
    }

    /// F12, D9, D10: one slot per chat; a set waits once for its instant, fires once (claimed in the
    /// record first, so a restart fires nothing again), late when the box was down at the time;
    /// each set and clear moves the generation on, a clear keeping it as the box's tombstone.
    @Test func aBoxReminderFiresOnceClaimedFirstAndLateAfterADownTime() throws {
        let (clock, put) = clocked()
        defer { put() }
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        rig.host.layoutStore.commit(.active)
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let lines = Lines(hc.id)
        let at = clock.now.addingTimeInterval(600)
        #expect(rig.host.setReminder(hc, LinkReminder(at: Self.ms(at), note: "standup", zone: "Europe/Berlin")))
        #expect(hc.record.reminderGen == 1 && rig.host.boxReminders.waitsUntil == at && lines.count("reminder set") == 1)
        #expect(HostMeta.meta(hc).reminder?.zone == "Europe/Berlin" && HostMeta.meta(hc).reminder?.firedAt == nil)
        clock.move(600)
        #expect(hc.record.reminder?.firedAt == Self.ms(at) && hc.record.reminder?.late == false && lines.count("reminder fired") == 1)
        #expect(rig.host.boxReminders.waitsUntil == nil)
        rig.restart()
        try rig.host.start()
        #expect(lines.count("reminder fired") == 1)

        // Set again, then the box is down past its time: fired at the next start, late.
        let again = try #require(rig.host.chat(hc.id))
        #expect(rig.host.setReminder(again, LinkReminder(at: Self.ms(clock.now) + 60_000)) && again.record.reminderGen == 2)
        rig.host.stop()
        clock.timers.removeAll()
        clock.move(3600)
        rig.restart()
        try rig.host.start()
        let late = try #require(rig.host.chat(hc.id)?.record.reminder)
        #expect(late.firedAt == Self.ms(clock.now) && late.late && lines.count("reminder fired") == 2)

        // A claim that can't be kept says nothing; the next arming fires it.
        let third = try #require(rig.host.chat(hc.id))
        let write = HostChat.write
        defer { HostChat.write = write }
        let failing = Flag()
        HostChat.write = { data, url in
            if failing.value, url.lastPathComponent == "meta.json" { throw CocoaError(.fileWriteNoPermission) }
            try write(data, url)
        }
        #expect(rig.host.setReminder(third, LinkReminder(at: Self.ms(clock.now) + 1000)))
        failing.set(true)
        clock.move(1)
        #expect(third.record.reminder?.firedAt == nil && lines.count("reminder fired") == 2)
        failing.set(false)
        rig.host.armReminders()
        #expect(third.record.reminder?.firedAt != nil && lines.count("reminder fired") == 3)

        // Cleared: none, the generation moved on (a tombstone), no wait.
        #expect(rig.host.setReminder(third, nil))
        #expect(third.record.reminder == nil && third.record.reminderGen == 4 && rig.host.boxReminders.waitsUntil == nil && lines.count("reminder cleared") == 1)
    }

    /// F18, M5: a held message drained from the Mac is taken once by its id, in its place by when
    /// it was sent; drained again after a crash (no receipt reached the Mac) it's the box's
    /// already, never a second message. The dry run says the same per item; files stay on the Mac.
    @Test func aHeldMessageIsTakenOnceAndTheDryRunSaysSo() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let backend = StreamStandIn()
        rig.host.services.backend = { _, _ in backend }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let item = LayoutHeld(chatId: hc.id, id: "h-1", text: "from the mac", at: 1_900_000_000_000)
        let export = LayoutExport(
            export: "e4", windows: [],
            held: [item, LayoutHeld(chatId: "c-gone", id: "h-2", text: "x", at: 1), LayoutHeld(chatId: hc.id, id: "h-3", text: "y", at: 1, files: 2)])
        let dry = try #require(rig.host.layoutImport(export, id: "1").receipt?.items)
        try #require(dry.map(\.outcome) == [.take, .refuse, .refuse])
        #expect(dry[2].why == LayoutHeld.filesStay && rig.host.heldRecord(hc.id)?.holds("h-1") == false)

        let took = rig.host.drainHeld([item])
        #expect(took.map(\.outcome) == [.take])
        try await until { backend.calls.contains("send from the mac h-1") }
        // Again (the receipt lost): the box's already, sent once.
        #expect(rig.host.drainHeld([item]).map(\.outcome) == [.keepBox])
        #expect(rig.host.layoutImport(LayoutExport(export: "e5", windows: [], held: [item]), id: "2").receipt?.items.map(\.outcome) == [.keepBox])
        #expect(backend.calls.filter { $0.hasPrefix("send from the mac") }.count == 1)
        #expect(LinkPolicy.checkBox(.layoutImport, ControlArgs(layout: LayoutExport(export: "e6", windows: [], held: Array(repeating: item, count: LayoutExport.heldMax + 1))), nil, control: .full) != .allow)
    }

    /// Its place among the box's own held messages is by when each was sent.
    @Test func aDrainedMessageKeepsItsPlaceByWhenItWasSent() {
        var record = ArsenalRecord()
        let first = HeldSend(id: "a", text: "a", at: Date(timeIntervalSince1970: 10))
        let last = HeldSend(id: "c", text: "c", at: Date(timeIntervalSince1970: 30))
        record.queue = [first, last]
        let middle = HeldSend(id: "b", text: "b", at: Date(timeIntervalSince1970: 20))
        let took = record.takeDrained(middle)
        #expect(took && record.queue.map(\.id) == ["a", "b", "c"])
        let again = record.takeDrained(middle)
        let own = record.takeDrained(first)
        #expect(!again && !own)
        record.queue.removeAll { $0.id == "b" }
        let sent = record.takeDrained(middle)
        #expect(!sent && record.queue.count == 2)
        // Kept across a write and a read.
        let back = try? JSONDecoder().decode(ArsenalRecord.self, from: JSONEncoder().encode(record))
        #expect(back?.drained == ["b"])
    }

    /// F16, F35: an ask is kept before it goes; checked again at delivery (withdrawn when its
    /// asker no longer reaches the target); one open when the box stopped is interrupted at the
    /// next start and says so to a late answer. Until the switch box chats' asks are the Mac's.
    @Test func boxAsksAreKeptCheckedAtDeliveryAndInterruptedByARestart() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        // Dormant: the box answers no ask, and keeps no ledger.
        _ = rig.host.arsenalSaid("own", a)
        _ = rig.host.arsenalSaid("own", b)
        #expect(!rig.host.answersHere(a, "kore_ask", ["chat": b.id, "question": "?"], mac: true))
        let file = rig.paths.state.appendingPathComponent("asks.json")
        #expect(!FileManager.default.fileExists(atPath: file.path) && rig.host.askLedger.asks.isEmpty)

        let ledger = rig.host.askLedger
        let refused = ledger.open(asker: a.id, target: b.id, question: "which branch?")
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(ledger.deliver(refused.id, allowed: false) == nil && ledger.asks.first { $0.id == refused.id }?.ended == .withdrawn)
        let asked = ledger.open(asker: a.id, target: b.id, question: "which tests?")
        #expect(ledger.deliver(asked.id, allowed: true)?.delivered == true)
        #expect(ledger.deliver(asked.id, allowed: true) == nil)

        rig.restart()
        try rig.host.start()
        let after = rig.host.askLedger
        #expect(after.asks.first { $0.id == asked.id }?.ended == .interrupted && after.asks.first { $0.id == refused.id }?.ended == .withdrawn)
        #expect(after.answer(asked.id, from: b.id, "focused ones") == "the box restarted while that ask was open: it was interrupted")
        // One to a closed chat ends gone.
        let gone = after.open(asker: a.id, target: b.id, question: "and now?")
        let closing = try #require(rig.host.chat(b.id))
        rig.host.close(closing)
        #expect(after.asks.first { $0.id == gone.id }?.ended == .gone)
        // One past its life ends expired, delivered or answered.
        let own = rig.root.appendingPathComponent("asks-clock")
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        var now: Int64 = 1_000
        let timed = HostAskLedger(state: own, now: { now })
        let first = timed.open(asker: a.id, target: b.id, question: "1")
        let second = timed.open(asker: a.id, target: b.id, question: "2")
        #expect(timed.deliver(second.id, allowed: true) != nil)
        now += HostAskLedger.lifetime
        #expect(timed.deliver(first.id, allowed: true) == nil && timed.asks.first { $0.id == first.id }?.ended == .expired)
        #expect(timed.answer(second.id, from: b.id, "late") == "that ask expired (30 min)")
        #expect(timed.answer(second.id, from: a.id, "x") == "that ask is to another chat")
    }

    /// D14: a lost or unreadable window list comes back from the box's last good copy, said once;
    /// with that unreadable too, it's made again from the chats.
    @Test func aLostWindowListComesBackFromItsLastGoodCopy() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let windows = rig.paths.state.appendingPathComponent("windows.json")
        let backup = rig.paths.state.appendingPathComponent("windows.json.prev")
        let made = rig.host.layoutStore.layout
        #expect(FileManager.default.contentsEqual(atPath: windows.path, andPath: backup.path))
        rig.host.stop()
        try FileManager.default.removeItem(at: windows)
        rig.restart()
        try rig.host.start()
        #expect(rig.host.layoutStore.layout == made && rig.host.layoutStore.note == HostLayoutStore.restoredNote)
        #expect(FileManager.default.fileExists(atPath: windows.path))

        rig.host.stop()
        try Data("{torn".utf8).write(to: windows)
        try Data("{torn".utf8).write(to: backup)
        rig.restart()
        try rig.host.start()
        #expect(rig.host.layoutStore.note == HostLayoutStore.rebuiltNote && rig.host.layoutStore.layout.windows.first?.chatIds == [hc.id])
    }
}
