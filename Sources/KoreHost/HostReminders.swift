import Foundation
import LinkProtocol

@MainActor
final class BoxReminderClock {
    var waitsUntil: Date?
    var token = 0
}

extension HostDaemon {
    var remindersArmed: Bool { layoutStore.authority.mode == .active }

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
