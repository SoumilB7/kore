import Foundation
import Observation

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

    /// The time left as a tab shows it, rounded up: "10m" under the hour, "3h" under the day,
    /// "2d" past it.
    package static func left(_ seconds: TimeInterval) -> String {
        let minutes = Int((max(seconds, 0) / 60).rounded(.up))
        if minutes < 60 { return "\(max(minutes, 1))m" }
        let hours = Int((seconds / 3600).rounded(.up))
        if hours < 24 { return "\(hours)h" }
        return "\(Int((seconds / 86_400).rounded(.up)))d"
    }

    /// The time left at which `left` next shows something else (it changes as the time left
    /// reaches it): nil once it's due.
    package static func nextChange(_ seconds: TimeInterval) -> TimeInterval? {
        guard seconds > 0 else { return nil }
        let minutes = (seconds / 60).rounded(.up)
        if minutes < 60 { return (minutes - 1) * 60 }
        let hours = (seconds / 3600).rounded(.up)
        if hours < 24 { return max((hours - 1) * 3600, 59 * 60) }
        return max(((seconds / 86_400).rounded(.up) - 1) * 86_400, 23 * 3600)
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
@MainActor @Observable
package final class Reminders {
    package static let shared = Reminders()

    /// What it waits on (tests move one by hand).
    @ObservationIgnored package var clock: any AwakeClock
    /// The chats with a reminder, held weakly (a closed or freed chat is never kept for one).
    /// A dictionary, not NSHashTable: kore-host builds this for Linux, whose Foundation has none.
    @ObservationIgnored private var chats: [ObjectIdentifier: Held] = [:]
    private struct Held { weak var chat: Chat? }
    @ObservationIgnored private var timer: AwakeTimer?
    /// When the one wait ends; nil while there's none. It ends at the earliest reminder still to
    /// come, or sooner where a tab's time left would read differently.
    @ObservationIgnored package private(set) var waitsUntil: Date?
    /// How many waits it has made (tests: one per change, never one per chat).
    @ObservationIgnored package private(set) var waitsMade = 0
    /// The time the tabs' time left is drawn for: moved only as a label changes, so only the
    /// tabs with a reminder draw again, and only then.
    package private(set) var labelsAt: Date

    package init(clock: any AwakeClock = SystemClock()) {
        self.clock = clock
        labelsAt = clock.now
    }

    /// It waits on anything (the idle cost: nothing while no chat has a reminder).
    package var waiting: Bool { timer != nil }

    /// A chat's reminder was set or cleared, or the chat closed.
    func changed(_ chat: Chat) {
        if chat.reminderState != nil, !chat.closed { chats[ObjectIdentifier(chat)] = Held(chat: chat) } else { chats[ObjectIdentifier(chat)] = nil }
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
        chats = chats.filter { $0.value.chat != nil }
        for chat in chats.values.compactMap(\.chat) {
            guard var state = chat.reminderState, !chat.closed else {
                chats[ObjectIdentifier(chat)] = nil
                continue
            }
            guard !state.due else { continue }
            // A wait ends to the millisecond: a hair early is on time.
            if state.reminder.at.timeIntervalSince(now) <= 0.001 {
                state.due = true
                chat.reminderState = state
            } else {
                let left = state.reminder.at.timeIntervalSince(now)
                let change = ChatReminder.nextChange(left).map { state.reminder.at.addingTimeInterval(-$0) } ?? state.reminder.at
                next = min(next ?? change, change)
            }
        }
        labelsAt = now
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
    /// The time left on a reminder still to come, as its tab shows it ("45m"); nil for none.
    package var reminderLeft: String? {
        guard let state = reminderState, !state.due else { return nil }
        return ChatReminder.left(state.reminder.at.timeIntervalSince(reminders.labelsAt))
    }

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

// MARK: - Set a timer, after an ETA

extension Chat {
    /// What the owner's "Set a timer" sends: the chat sets its own reminder (`kore_remind`).
    package static let timerAsk = "Please set a timer on this chat for the next time you need me to check it."

    /// The owner asks how long something will take: "eta", "how long", "when will…", "time left".
    package nonisolated static func asksETA(_ text: String) -> Bool {
        let words = text.lowercased()
        let patterns = [#"\betas?\b"#, #"\bhow long\b"#, #"\bwhen will\b"#, #"\btime left\b"#, #"\bhow much longer\b"#]
        return patterns.contains { words.range(of: $0, options: .regularExpression) != nil }
    }

    /// "Set a timer": its message sent as the owner's, the offer gone.
    package func setTimerFromOffer() {
        guard timerOffered else { return }
        timerOffered = false
        sendFromLink(Self.timerAsk)
    }

    /// The offer used another way (the owner sets the time himself): gone, nothing sent.
    package func dropTimerOffer() { timerOffered = false }
}
