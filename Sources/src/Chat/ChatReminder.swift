import Foundation

/// A reminder on a chat ("alert back"): once `at` comes, the chat's tab and its right side show a
/// red dot until it's cleared (the dot clicked, Clear in its menu, a message sent in it). Set by
/// the owner from the tab's menu, or by a chat through Arsenal. Kept with the chat's tab.
package struct ChatReminder: Codable, Equatable, Sendable {
    package enum SetBy: Codable, Equatable, Sendable {
        case user
        /// Another chat, by its name as the owner sees it.
        case chat(String)
    }

    package var at: Date
    /// One line, shown on the dot's hover.
    package var note: String?
    package var setBy: SetBy

    package init(at: Date, note: String? = nil, setBy: SetBy = .user) {
        self.at = at
        self.note = Self.line(note)
        self.setBy = setBy
    }

    /// A note as one line: its first, trimmed; nil when empty.
    package static func line(_ note: String?) -> String? {
        let first = note?.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces)
        return first?.isEmpty == false ? first : nil
    }
}

/// Every chat's reminder on one timer: a single wait until the earliest one not yet due,
/// made again whenever one changes, and none at all while no chat has one. Nothing polls; a
/// wake or a clock change checks once (`clockMoved`).
@MainActor
package final class Reminders {
    package static let shared = Reminders()

    /// What it waits on (tests move one by hand).
    package var clock: any AwakeClock
    private let chats = NSHashTable<Chat>.weakObjects()
    private var timer: AwakeTimer?
    /// When the one wait ends; nil while there's none.
    package private(set) var waitsUntil: Date?
    /// How many waits it has made (tests: one per change, never one per chat).
    package private(set) var waitsMade = 0

    package init(clock: any AwakeClock = SystemClock()) { self.clock = clock }

    /// It waits on anything (the idle cost: nothing while no chat has a reminder).
    package var waiting: Bool { timer != nil }

    /// A chat's reminder was set or cleared, or the chat closed.
    func changed(_ chat: Chat) {
        if chat.reminderState != nil, !chat.closed { chats.add(chat) } else { chats.remove(chat) }
        schedule()
    }

    /// The Mac woke or its clock was set: each reminder is checked once, the wait made again.
    package func clockMoved() {
        timer = nil
        waitsUntil = nil
        schedule()
    }

    /// Each reminder whose time has come is due; the one wait is for the earliest still to come.
    private func schedule() {
        let now = clock.now
        var next: Date?
        for chat in chats.allObjects {
            guard var state = chat.reminderState, !chat.closed else {
                chats.remove(chat)
                continue
            }
            guard !state.due else { continue }
            // A wait ends to the millisecond: a hair early is on time.
            if state.reminder.at.timeIntervalSince(now) <= 0.001 {
                state.due = true
                chat.reminderState = state
            } else {
                next = min(next ?? state.reminder.at, state.reminder.at)
            }
        }
        guard next != waitsUntil || (next != nil && timer == nil) else { return }
        timer = nil
        waitsUntil = next
        guard let next else { return }
        waitsMade += 1
        timer = clock.at(next) { [weak self] in self?.came() }
    }

    private func came() {
        timer = nil
        waitsUntil = nil
        schedule()
    }
}

extension Chat {
    /// When its reminder comes, and what it says; nil when it has none.
    package var reminder: ChatReminder? { reminderState?.reminder }
    /// Its reminder came: the red dot shows until it's cleared.
    package var reminderDue: Bool { reminderState?.due == true }

    /// A reminder at `at` (any it had is replaced); `by` is who set it.
    package func remind(at: Date, note: String? = nil, by: ChatReminder.SetBy = .user) {
        guard !closed else { return }
        reminderState = ReminderState(reminder: ChatReminder(at: at, note: note, setBy: by))
        reminders.changed(self)
        onReminderChanged?()
    }

    /// Its reminder as its tab kept it (a relaunch): one that came meanwhile is due at once.
    package func restoreReminder(_ kept: ChatReminder?) {
        guard let kept, !closed else { return }
        reminderState = ReminderState(reminder: kept)
        reminders.changed(self)
    }

    /// Its reminder gone, due or not.
    package func clearReminder() {
        guard reminderState != nil else { return }
        reminderState = nil
        reminders.changed(self)
        onReminderChanged?()
    }
}

/// A chat's reminder and whether it came.
package struct ReminderState: Equatable {
    var reminder: ChatReminder
    var due = false
}
