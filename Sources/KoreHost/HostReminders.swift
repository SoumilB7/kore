import Foundation
import LinkProtocol

/// Box reminders (0.3.14 S4c; F12, D9, D10, INV-11): one slot per chat, in its record, with a
/// generation the box moves on at each set and clear. A slot's instant fires once: the fire is
/// claimed in the record before it's said (a crash between leaves it claimed, never fired twice),
/// labelled late when the box was down at the time, one journal line per set, clear and fire, and
/// in the chat's meta to every viewer as a dot only. Dormant: the one wait is armed only while
/// the box lays out its windows (`authority` active, from the switch, S6); before it, a reminder
/// a move brought is kept for the next move (F17), never fired or shown here.
@MainActor
final class BoxReminderClock {
    /// When the one wait ends: the earliest slot still to come; nil while none (or dormant).
    var waitsUntil: Date?
    /// Moved on by each arming: a wait made before it does nothing when it ends.
    var token = 0
}

extension HostDaemon {
    /// The box fires and shows its reminders: from the switch on.
    var remindersArmed: Bool { layoutStore.authority.mode == .active }

    /// Sets a chat's slot, or clears it (nil; its generation kept as the box's tombstone). False
    /// before the switch: the Mac keeps box chats' reminders until then.
    @discardableResult
    func setReminder(_ hc: HostChat, _ reminder: LinkReminder?) -> Bool {
        guard remindersArmed else { return false }
        var slot = reminder
        slot?.firedAt = nil
        let gen = (hc.record.reminderGen ?? 0) + 1
        hc.setReminderSlot(slot, gen: gen)
        try? hc.saveRecord()
        HostJournal.note(slot == nil ? "reminder cleared" : "reminder set", ["chat": hc.id, "gen": "\(gen)", "at": slot.map { "\($0.at)" }])
        broadcast(chats: [hc])
        armReminders()
        return true
    }

    /// Each slot whose instant came fires now; one wait for the earliest still to come. Again at
    /// every change, at start, at the switch and as a wait ends.
    func armReminders() {
        let clock = boxReminders
        clock.token += 1
        clock.waitsUntil = nil
        guard remindersArmed else { return }
        let now = HostChat.now()
        var next: Date?
        for hc in chats {
            guard hc.record.reminderGen != nil, let reminder = hc.record.reminder, reminder.firedAt == nil else { continue }
            let at = Date(timeIntervalSince1970: Double(reminder.at) / 1000)
            // A wait ends to the millisecond: a hair early is on time.
            if at.timeIntervalSince(now) <= 0.001 {
                fireReminder(hc, reminder, at: now)
            } else {
                next = min(next ?? at, at)
            }
        }
        guard let next else { return }
        clock.waitsUntil = next
        let token = clock.token
        HostChat.at(next) { [weak self] in
            guard let self, self.boxReminders.token == token else { return }
            self.armReminders()
        }
    }

    /// Claimed in the record first; only a kept claim is said (journal, meta).
    private func fireReminder(_ hc: HostChat, _ reminder: LinkReminder, at now: Date) {
        var fired = reminder
        fired.firedAt = Int64(now.timeIntervalSince1970 * 1000)
        hc.setReminderSlot(fired, gen: hc.record.reminderGen)
        do {
            try hc.saveRecord()
        } catch {
            hc.setReminderSlot(reminder, gen: hc.record.reminderGen)
            HostJournal.note("reminder not claimed", ["chat": hc.id, "error": "\(error)"], level: .error)
            return
        }
        HostJournal.note("reminder fired", ["chat": hc.id, "gen": hc.record.reminderGen.map { "\($0)" }, "late": fired.late ? "yes" : "no"])
        broadcast(chats: [hc])
    }
}
