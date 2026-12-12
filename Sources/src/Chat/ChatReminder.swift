import Foundation
import Observation

package struct ChatReminder: Codable, Equatable, Sendable {
    package enum SetBy: Codable, Equatable, Sendable {
        case user
        case chat(String)
    }

    package var at: Date
    package var note: String?
    package var setBy: SetBy

    package init(at: Date, note: String? = nil, setBy: SetBy = .user) {
        self.at = at
        self.note = Self.line(note)
        self.setBy = setBy
    }

    package static func left(_ seconds: TimeInterval) -> String {
        let minutes = Int((max(seconds, 0) / 60).rounded(.up))
        if minutes < 60 { return "\(max(minutes, 1))m" }
        let hours = Int((seconds / 3600).rounded(.up))
        if hours < 24 { return "\(hours)h" }
        return "\(Int((seconds / 86_400).rounded(.up)))d"
    }

    static func nextChange(_ seconds: TimeInterval) -> TimeInterval? {
        guard seconds > 0 else { return nil }
        let minutes = (seconds / 60).rounded(.up)
        if minutes < 60 { return (minutes - 1) * 60 }
        let hours = (seconds / 3600).rounded(.up)
        if hours < 24 { return max((hours - 1) * 3600, 59 * 60) }
        return max(((seconds / 86_400).rounded(.up) - 1) * 86_400, 23 * 3600)
    }

    package static func line(_ note: String?) -> String? {
        let first = note?.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces)
        return first?.isEmpty == false ? first : nil
    }
}

@MainActor @Observable
package final class Reminders {
    package static let shared = Reminders()

    @ObservationIgnored package var clock: any AwakeClock
    // Not NSHashTable: kore-host builds this for Linux, whose Foundation lacks it.
    @ObservationIgnored private var chats: [ObjectIdentifier: Held] = [:]
    private struct Held { weak var chat: Chat? }
    @ObservationIgnored private var timer: AwakeTimer?
    @ObservationIgnored package private(set) var waitsUntil: Date?
    @ObservationIgnored private(set) var waitsMade = 0
    package private(set) var labelsAt: Date

    package init(clock: any AwakeClock = SystemClock()) {
        self.clock = clock
        labelsAt = clock.now
    }

    package var waiting: Bool { timer != nil }

    func changed(_ chat: Chat) {
        if chat.reminderState != nil, !chat.closed { chats[ObjectIdentifier(chat)] = Held(chat: chat) } else { chats[ObjectIdentifier(chat)] = nil }
        schedule()
    }

    package func clockMoved() {
        timer = nil
        waitsUntil = nil
        schedule()
    }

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
    package var reminder: ChatReminder? { reminderState?.reminder }
    package var reminderDue: Bool { reminderState?.due == true }
    package var reminderLeft: String? {
        guard let state = reminderState, !state.due else { return nil }
        return ChatReminder.left(state.reminder.at.timeIntervalSince(reminders.labelsAt))
    }

    package func remind(at: Date, note: String? = nil, by: ChatReminder.SetBy = .user) {
        guard !closed else { return }
        reminderState = ReminderState(reminder: ChatReminder(at: at, note: note, setBy: by))
        reminders.changed(self)
        onReminderChanged?()
    }

    package func restoreReminder(_ kept: ChatReminder?) {
        guard let kept, !closed else { return }
        reminderState = ReminderState(reminder: kept)
        reminders.changed(self)
    }

    package func mirrorReminder(_ kept: ChatReminder?, due: Bool = false) {
        let next = kept.map { ReminderState(reminder: $0, due: due) }
        guard !closed, next != reminderState else { return }
        reminderState = next
        reminders.changed(self)
    }

    package func clearReminder() {
        guard reminderState != nil else { return }
        reminderState = nil
        reminders.changed(self)
        onReminderChanged?()
    }
}

struct ReminderState: Equatable {
    var reminder: ChatReminder
    var due = false
}
