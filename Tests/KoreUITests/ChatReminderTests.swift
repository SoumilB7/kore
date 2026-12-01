import Foundation
import KoreCore
@testable import src
import Testing

@testable import KoreUI

/// Chat reminders on one timer, on clocks moved by hand: due at its time, made again on a
/// change, gone on a clear, the earliest first, kept with the tab, due at once when it's past at
/// launch, checked again on a wake or a clock change, and no wait at all while none is set.
@MainActor
@Suite("Chat reminders")
struct ChatReminderTests {
    private static let folder = URL(fileURLWithPath: "/tmp/kore-reminder-tests", isDirectory: true)

    private func chats(_ n: Int, clock: any AwakeClock) -> (Reminders, [Chat]) {
        let reminders = Reminders(clock: clock)
        let chats = (0..<n).map { _ in
            let chat = Chat(provider: .claude, folder: Self.folder)
            chat.reminders = reminders
            return chat
        }
        return (reminders, chats)
    }

    @Test func comesAtItsTime() {
        let clock = HandClock()
        let (reminders, chats) = chats(1, clock: clock)
        let chat = chats[0]
        chat.remind(at: clock.now.addingTimeInterval(60), note: "check the deploy")
        #expect(chat.reminder?.note == "check the deploy")
        #expect(chat.reminder?.setBy == .user)
        #expect(reminders.waiting)
        clock.advance(by: 59)
        #expect(!chat.reminderDue)
        clock.advance(by: 1)
        #expect(chat.reminderDue)
        // Due, it waits on nothing more.
        #expect(!reminders.waiting)
    }

    @Test func aNewTimeReplacesTheWait() {
        let clock = HandClock()
        let (reminders, chats) = chats(1, clock: clock)
        let chat = chats[0]
        chat.remind(at: clock.now.addingTimeInterval(60))
        chat.remind(at: clock.now.addingTimeInterval(120), by: .chat("Kore-2"))
        #expect(chat.reminderLeft == "2m")
        #expect(reminders.waitsUntil == clock.now.addingTimeInterval(60))
        #expect(chat.reminder?.setBy == .chat("Kore-2"))
        clock.advance(by: 90)
        #expect(!chat.reminderDue)
        clock.advance(by: 30)
        #expect(chat.reminderDue)
        // A due one set again waits again.
        chat.remind(at: clock.now.addingTimeInterval(30))
        #expect(!chat.reminderDue)
        #expect(reminders.waiting)
    }

    @Test func clearedItNeverComes() {
        let clock = HandClock()
        let (reminders, chats) = chats(1, clock: clock)
        let chat = chats[0]
        chat.remind(at: clock.now.addingTimeInterval(60))
        chat.clearReminder()
        #expect(chat.reminder == nil)
        #expect(!reminders.waiting)
        clock.advance(by: 120)
        #expect(!chat.reminderDue)
        // Due, then cleared: the dot goes.
        chat.remind(at: clock.now.addingTimeInterval(10))
        clock.advance(by: 10)
        #expect(chat.reminderDue)
        chat.clearReminder()
        #expect(!chat.reminderDue && chat.reminder == nil)
    }

    @Test func theEarliestFirstOnOneWait() {
        let clock = HandClock()
        let (reminders, chats) = chats(3, clock: clock)
        let start = clock.now
        chats[0].remind(at: start.addingTimeInterval(300))
        chats[1].remind(at: start.addingTimeInterval(60))
        chats[2].remind(at: start.addingTimeInterval(180))
        #expect(reminders.waitsUntil == start.addingTimeInterval(60))
        clock.advance(by: 60)
        #expect(chats.map(\.reminderDue) == [false, true, false])
        // Next, the others' time left reads a minute less.
        #expect(reminders.waitsUntil == start.addingTimeInterval(120))
        clock.advance(by: 120)
        #expect(chats.map(\.reminderDue) == [false, true, true])
        // The earliest cleared: the wait moves to the next.
        let (later, others) = self.chats(2, clock: clock)
        others[0].remind(at: clock.now.addingTimeInterval(10))
        others[1].remind(at: clock.now.addingTimeInterval(20))
        others[0].clearReminder()
        #expect(later.waitsUntil == clock.now.addingTimeInterval(20))
    }

    @Test func oneWaitHoweverManyChats() {
        let clock = JumpClock()
        let (reminders, chats) = chats(5, clock: clock)
        #expect(!reminders.waiting && clock.pending == 0)
        for (i, chat) in chats.enumerated() { chat.remind(at: clock.now.addingTimeInterval(Double(600 - i * 60))) }
        #expect(clock.pending == 1)
        #expect(reminders.waitsUntil == clock.now.addingTimeInterval(60))
        for chat in chats { chat.clearReminder() }
        #expect(clock.pending == 0 && !reminders.waiting)
        // A chat closed with its reminder leaves the wait.
        chats[0].remind(at: clock.now.addingTimeInterval(60))
        #expect(clock.pending == 1)
        chats[0].close()
        #expect(clock.pending == 0)
    }

    @Test func pastDueAtLaunchShowsAtOnce() throws {
        let clock = HandClock()
        let (reminders, chats) = chats(1, clock: clock)
        var saved = Workspace.Saved.Tab(provider: "claude", session: nil)
        saved.reminder = ChatReminder(at: clock.now.addingTimeInterval(-3600), note: "standup")
        let restored = try #require(Workspace.tab(saved, in: Self.folder).chat)
        restored.reminders = reminders
        restored.restoreReminder(saved.reminder)
        #expect(restored.reminderDue)
        #expect(restored.reminder?.note == "standup")
        #expect(!reminders.waiting)
        _ = chats
    }

    @Test func keptWithTheTab() throws {
        let clock = HandClock()
        let (_, chats) = chats(1, clock: clock)
        let chat = chats[0]
        let at = Date(timeIntervalSince1970: 1_900_000_000)
        chat.remind(at: at, note: "look at the build\nsecond line", by: .chat("Kore-2"))
        let saved = Workspace.savedChat(chat)
        let data = try JSONEncoder().encode(saved)
        let back = try JSONDecoder().decode(Workspace.Saved.Tab.self, from: data)
        #expect(back.reminder == ChatReminder(at: at, note: "look at the build", setBy: .chat("Kore-2")))
        let restored = try #require(Workspace.tab(back, in: Self.folder).chat)
        #expect(restored.reminder == back.reminder)
        // None set, none saved: an older build's tab reads the same.
        chat.clearReminder()
        #expect(Workspace.savedChat(chat).reminder == nil)
        let old = try JSONDecoder().decode(Workspace.Saved.Tab.self, from: Data(#"{"provider":"claude"}"#.utf8))
        #expect(old.reminder == nil)
    }

    @Test func aWakeOrClockChangeChecksOnce() {
        let clock = JumpClock()
        let (reminders, chats) = chats(2, clock: clock)
        let start = clock.now
        chats[0].remind(at: start.addingTimeInterval(3600))
        chats[1].remind(at: start.addingTimeInterval(7200))
        // The clock set two hours on: the wait, on its own clock, hasn't ended.
        clock.now = start.addingTimeInterval(5400)
        #expect(chats.map(\.reminderDue) == [false, false])
        reminders.clockMoved()
        #expect(chats.map(\.reminderDue) == [true, false])
        #expect(clock.pending == 1)
        #expect(chats[1].reminderLeft == "30m")
        #expect(reminders.waitsUntil == start.addingTimeInterval(5460))
        // Set back: the wait is made again for the time left.
        clock.now = start
        let made = reminders.waitsMade
        reminders.clockMoved()
        #expect(reminders.waitsMade == made + 1)
        #expect(clock.pending == 1)
        #expect(!chats[1].reminderDue)
    }

    @Test func sendingClearsIt() {
        let clock = HandClock()
        let (reminders, chats) = chats(1, clock: clock)
        let chat = chats[0]
        chat.remind(at: clock.now.addingTimeInterval(5))
        clock.advance(by: 5)
        #expect(chat.reminderDue)
        // A typed /rename: sent from the composer, no CLI started.
        chat.draft = "/rename back"
        chat.send()
        #expect(chat.draft.isEmpty)
        #expect(chat.reminder == nil && !chat.reminderDue)
        #expect(!reminders.waiting)
        chat.close()
    }

    @Test func timeLeftRoundsUp() {
        let cases: [(TimeInterval, String)] = [
            (1, "1m"), (60, "1m"), (61, "2m"), (540, "9m"), (599, "10m"), (600, "10m"), (2700, "45m"), (3540, "59m"),
            (3541, "1h"), (3600, "1h"), (3601, "2h"), (3 * 3600, "3h"), (23 * 3600, "23h"), (23 * 3600 + 1, "1d"),
            (86_400, "1d"), (2 * 86_400, "2d"), (2 * 86_400 + 1, "3d"),
        ]
        for (seconds, label) in cases { #expect(ChatReminder.left(seconds) == label, "\(seconds)") }
        // Each label holds until the next change, and changes there.
        for seconds in stride(from: 30.0, through: 4 * 86_400, by: 997) {
            let change = try! #require(ChatReminder.nextChange(seconds))
            #expect(change < seconds)
            #expect(ChatReminder.left(change + 0.5) == ChatReminder.left(seconds), "\(seconds)")
            if change > 0 { #expect(ChatReminder.left(change) != ChatReminder.left(seconds), "\(seconds)") }
        }
    }

    /// The tab's time left moves at its minute and hour boundaries only: one wait for each, none between.
    @Test func timeLeftMovesAtItsBoundaries() {
        let clock = HandClock()
        let (reminders, chats) = chats(2, clock: clock)
        let chat = chats[0]
        chat.remind(at: clock.now.addingTimeInterval(3 * 3600))
        #expect(chat.reminderLeft == "3h")
        let drawn = reminders.labelsAt
        clock.advance(by: 3599)
        #expect(chat.reminderLeft == "3h")
        #expect(reminders.labelsAt == drawn)
        clock.advance(by: 1)
        #expect(chat.reminderLeft == "2h")
        clock.advance(by: 3600)
        #expect(chat.reminderLeft == "1h")
        clock.advance(by: 59)
        #expect(chat.reminderLeft == "1h")
        clock.advance(by: 1)
        #expect(chat.reminderLeft == "59m")
        let made = reminders.waitsMade
        clock.advance(by: 30)
        #expect(chat.reminderLeft == "59m" && reminders.waitsMade == made)
        clock.advance(by: 30)
        #expect(chat.reminderLeft == "58m" && reminders.waitsMade == made + 1)
        // A chat with none shows none, and a due one's dot takes the time's place.
        #expect(chats[1].reminderLeft == nil)
        clock.advance(by: 58 * 60)
        #expect(chat.reminderDue && chat.reminderLeft == nil)
        #expect(!reminders.waiting)
    }

    @Test func anETAQuestion() {
        for yes in ["what's the ETA?", "eta on this", "How long will it take?", "When will the build be done", "time left?", "how much longer"] {
            #expect(Chat.asksETA(yes), "\(yes)")
        }
        for no in ["hello", "the beta build", "metadata", "long story", "will it work", "left the room on time"] {
            #expect(!Chat.asksETA(no), "\(no)")
        }
    }

    @Test func noteIsOneLine() {
        #expect(ChatReminder.line("  hi there \nmore") == "hi there")
        #expect(ChatReminder.line("   ") == nil)
        #expect(ChatReminder.line(nil) == nil)
    }
}

/// A clock whose time is set by hand and whose waits never end by themselves: what a wall clock
/// set forward or back does to a wait on the system's own clock.
@MainActor
final class JumpClock: AwakeClock {
    var now = Date(timeIntervalSince1970: 1_793_000_000)
    private let live = Live()

    var pending: Int { live.count }

    func at(_ date: Date, _ action: @escaping @MainActor () -> Void) -> AwakeTimer {
        let live = live
        live.add()
        return AwakeTimer { live.remove() }
    }

    private final class Live: @unchecked Sendable {
        private var n = 0
        private let lock = NSLock()
        var count: Int { lock.withLock { n } }
        func add() { lock.withLock { n += 1 } }
        func remove() { lock.withLock { n -= 1 } }
    }
}
