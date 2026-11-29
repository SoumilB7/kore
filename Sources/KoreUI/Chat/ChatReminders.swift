import AppKit
import HostClient
import src
import SwiftUI

// Chat reminders in the windows ("alert back", `ChatReminder`): the hourglass by the composer
// opens one Kore popup; set, it and the tab show the time left, and its click says when, with
// Clear; come, a red dot shows on it, on the chat's tab (the strip, `»N`'s row and `»N` itself, a
// narrow window's name) and at the top of its right side, where a click clears it. A message sent
// in the chat clears it too.

@MainActor
package enum ChatReminders {
    /// The popup's quick picks, each a time from now.
    static let picks: [(title: String, at: (Date) -> Date)] = [
        ("15 min", { $0.addingTimeInterval(15 * 60) }),
        ("30 min", { $0.addingTimeInterval(30 * 60) }),
        ("1 h", { $0.addingTimeInterval(3600) }),
        ("2 h", { $0.addingTimeInterval(2 * 3600) }),
        ("4 h", { $0.addingTimeInterval(4 * 3600) }),
        ("Tomorrow 9:00", { tomorrowNine(after: $0) }),
    ]

    /// A wake or a clock set: every reminder is checked once (the wait's own clock goes on through
    /// a sleep, not through a clock change).
    static func install() {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Reminders.shared.clockMoved() }
        }
        NotificationCenter.default.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Reminders.shared.clockMoved() }
        }
    }

    /// The hourglass's one row while a reminder is set: when it comes (or, come, what it
    /// says), and Clear.
    static func clearRow(_ chat: Chat) -> String? {
        guard let reminder = chat.reminder else { return nil }
        return chat.reminderDue ? "\(note(reminder)) · Clear" : "Back to this at \(when(reminder.at)) · Clear"
    }

    /// The popup: a quick pick sets it at once, with the note typed so far; Set takes the field's
    /// own time.
    /// `above`: where it opens upward from (over the composer, from the hourglass); nil centres it.
    static func ask(_ chat: Chat, in window: NSWindow?, above: CGPoint? = nil) {
        Task { @MainActor in
            let question = AskQuestion(
                title: "Remind me", detail: chat.title, choices: [AskChoice("Cancel", .cancel), AskChoice("Set", .accent)], preferred: 1,
                field: "", fieldPrompt: "Or in… 45m, 1h 30m", key: "remind", picks: picks.map(\.title), note: "Note", above: above)
            let answer = await KoreAsk.shared.ask(question, in: window)
            let now = Date()
            let at: Date? = switch answer.choice {
            case 1: duration(answer.text).map { now.addingTimeInterval($0) }
            case 2...: picks.indices.contains(answer.choice - 2) ? picks[answer.choice - 2].at(now) : nil
            default: nil
            }
            guard let at else { return }
            chat.remind(at: at, note: answer.note, by: .user)
            UILog.event("reminder-set", ["in": String(Int(at.timeIntervalSince(now)))])
        }
    }

    /// A typed time from now: "45m", "1h 30m", "1.5h", "2 hours", "90" (minutes), "20s"; nil for
    /// anything else, or none.
    package static func duration(_ text: String) -> TimeInterval? {
        let typed = text.lowercased().trimmingCharacters(in: .whitespaces)
        if let minutes = Double(typed) { return minutes > 0 ? minutes * 60 : nil }
        let units: [(names: [String], seconds: Double)] = [
            (["d", "day", "days"], 86_400), (["h", "hr", "hrs", "hour", "hours"], 3600),
            (["m", "min", "mins", "minute", "minutes"], 60), (["s", "sec", "secs", "second", "seconds"], 1),
        ]
        var total = 0.0
        var rest = Substring(typed)
        while !rest.isEmpty {
            rest = rest.drop { $0 == " " }
            let number = rest.prefix { $0.isNumber || $0 == "." }
            guard let value = Double(number) else { return nil }
            rest = rest.dropFirst(number.count).drop { $0 == " " }
            let word = rest.prefix { $0.isLetter }
            guard let unit = units.first(where: { $0.names.contains(String(word)) }) else { return nil }
            total += value * unit.seconds
            rest = rest.dropFirst(word.count)
        }
        return total > 0 ? total : nil
    }

    /// 9:00 the next morning.
    package static func tomorrowNine(after now: Date, calendar: Calendar = .current) -> Date {
        let day = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
    }

    /// "5:30 PM" today, "tomorrow 9:00 AM", else with its day.
    package static func when(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let next = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: next) { return "tomorrow \(time)" }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) + " " + time
    }

    /// The tab's hover line: when it comes, or what it says once it has.
    package static func tip(_ chat: Chat?) -> String? {
        guard let chat, let reminder = chat.reminder else { return nil }
        guard chat.reminderDue else { return "Reminds you at \(when(reminder.at))" }
        return note(reminder)
    }

    /// What a come reminder says on its dot: its note, and who set it when it was another chat.
    static func note(_ reminder: ChatReminder) -> String {
        let from: String? = if case .chat(let name) = reminder.setBy { "from \(name)" } else { nil }
        return [reminder.note ?? "Reminder", from].compactMap { $0 }.joined(separator: " · ")
    }

    /// A tab whose chat (or one of its board's) has a reminder that came.
    static func due(_ tab: ChatTab) -> Bool {
        if tab.agent == nil, tab.chat?.reminderDue == true { return true }
        return tab.board?.orderedChats.contains { $0.reminderDue } == true
    }
}

/// A come reminder's red dot on a tab's mark, its name or `»N`: only seen, the tab takes the click.
struct ReminderMark: View {
    let due: Bool
    let story: StoryID

    var body: some View {
        if due {
            Circle()
                .fill(Theme.danger)
                .frame(width: Size.dot, height: Size.dot)
                .allowsHitTesting(false)
                .accessibilityLabel(Text("Reminder"))
                .storyMark(story.part(.reminder))
        }
    }
}

/// A reminder still to come in a tab's mark's place: its time left, in the mark's own width (the
/// name beside it neither moves nor shortens).
struct ReminderLeft: View {
    let text: String
    let story: StoryID

    var body: some View {
        Text(text)
            .font(Chrome.markDigits)
            .foregroundStyle(Theme.danger)
            .lineLimit(1)
            .fixedSize()
            .frame(width: Size.logoTab, height: Size.logoTab)
            .accessibilityLabel(Text("Reminder in \(text)"))
            .storyMark(story.part(.remindsIn))
    }
}

/// Over the top of a shown chat while its reminder is still to come: when to come back, and
/// Clear. Only Clear takes a click; the rest lets clicks and scrolls through to the transcript.
struct ReminderBanner: View {
    let chat: Chat

    var body: some View {
        if let reminder = chat.reminder, !chat.reminderDue {
            HStack(spacing: Space.sm) {
                Text("Back to this at \(ChatReminders.when(reminder.at))")
                    .font(Chrome.label)
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .allowsHitTesting(false)
                    .storyMark(StoryID.Transcript.reminderBanner)
                Text("·").font(Chrome.label).foregroundStyle(Theme.tertiary).allowsHitTesting(false)
                Button("Clear") { chat.clearReminder() }
                    .buttonStyle(.plain)
                    .font(Chrome.label)
                    .foregroundStyle(Theme.text)
                    .storyID(StoryID.Transcript.reminderBanner.part(.cancel)) { chat.clearReminder() }
            }
            .padding(.horizontal, Space.md)
            .padding(.vertical, Space.xs)
            .background { Capsule().fill(Theme.reminderBanner).allowsHitTesting(false) }
            .transition(.opacity)
        }
    }
}

/// The hourglass in a square like the composer's `/` (its outline, stroke, radius, tone, target,
/// hover and press): just left of the composer, outside it, level with + and /; a window too
/// narrow for that has it in the bar before + (`Size.Reminder.outside`). None set, the hourglass
/// opens Remind me…; still to come, its time left in a faint red, the square's outline a faint red
/// ("10m" widens it to the left), a click shows when with Clear; come, the hourglass with a red
/// dot on the square's corner until it's cleared. Its popups open upward from just above the
/// composer, their left edge on it. It has no wait of its own: its time left reads
/// `Reminders.labelsAt`, as the tab's does.
struct ReminderButton: View {
    let chat: Chat
    let window: () -> NSWindow?
    /// The composer's top (global): its popups open above it.
    let composerTop: () -> CGFloat
    /// In the bar's slot before +: the square centred in the slot, which it never outgrows.
    var inBar = false
    @StateObject private var hovered = Local(false)
    @StateObject private var frame = Held<CGRect>(.zero)

    private func click() {
        let window = window()
        guard let window, let content = window.contentView else { return ChatReminders.ask(chat, in: window) }
        // Upward from just above the composer, the left edge on the control's (kept in the window).
        let bottom = content.bounds.height - composerTop() + Size.Reminder.popupGap
        let left = max(0, min(frame.value.minX, content.bounds.width - Size.Ask.width))
        guard let row = ChatReminders.clearRow(chat) else { return ChatReminders.ask(chat, in: window, above: CGPoint(x: left, y: bottom)) }
        let height = Layout.Options.menuRow + Space.xs * 2
        OptionsMenu.shared.show([OptionItem(row) { chat.clearReminder() }], at: CGPoint(x: frame.value.minX, y: bottom + height), in: window, source: "reminder")
    }

    var body: some View {
        let left = chat.reminderLeft
        let tone = hovered.value ? Theme.text : Theme.secondary
        Button { click() } label: {
            Group {
                if let left {
                    Text(left)
                        .font(Glyph.reminderLeft)
                        .foregroundStyle(Theme.reminderLeft)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, Size.Reminder.labelInset)
                        .storyMark(StoryID.Composer.reminder.part(.remindsIn))
                } else {
                    Image(systemName: "hourglass")
                        .font(Glyph.reminder)
                        .foregroundStyle(tone)
                }
            }
            .frame(minWidth: Size.slashGlyph, minHeight: Size.slashGlyph, maxHeight: Size.slashGlyph)
            .overlay(RoundedRectangle(cornerRadius: Radius.glyph).stroke(left != nil ? Theme.reminderOutline : tone, lineWidth: Size.slashStroke))
            .overlay(alignment: .topTrailing) {
                if chat.reminderDue {
                    Circle()
                        .fill(Theme.danger)
                        .frame(width: Size.Reminder.dueDot, height: Size.Reminder.dueDot)
                        .background(Circle().fill(Theme.background).padding(-Size.Reminder.dueRing))
                        .offset(x: Size.Reminder.dueOffset, y: -Size.Reminder.dueOffset)
                        .allowsHitTesting(false)
                        .accessibilityLabel(Text("Reminder"))
                        .storyMark(StoryID.Composer.reminder.part(.reminder))
                }
            }
            // The square centred in its target, 6 pt in from the right as in `/`'s; outside, a
            // wider one grows to the left (its gap to the composer kept).
            .padding(.trailing, inBar ? 0 : (Size.iconButton - Size.slashGlyph) / 2)
            .frame(minWidth: Size.iconButton, maxWidth: inBar ? Size.iconButton : nil, minHeight: Size.iconButton, maxHeight: Size.iconButton,
                   alignment: inBar ? .center : .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip(ChatReminders.tip(chat) ?? "Remind me")
        .accessibilityLabel(Text(chat.reminder == nil ? "Remind me" : "Reminder"))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame.value = $0 }
        .storyID(StoryID.Composer.reminder) { click() }
    }
}

/// Under an answer to the owner's ETA question: one quiet button; it asks the chat to set its own
/// reminder (`kore_remind`). A chat that can't reach Kore (Codex below Full access on this Mac,
/// `Arsenal.unavailable`) can't set one: the button opens Remind me… for it instead.
struct SetTimerLine: View {
    let chat: Chat
    let window: NSWindow?
    @StateObject private var hovered = Local(false)

    private func use() {
        guard Arsenal.unavailable(chat) != nil else { return chat.setTimerFromOffer() }
        chat.dropTimerOffer()
        ChatReminders.ask(chat, in: window)
    }

    var body: some View {
        Button { use() } label: {
            HStack(spacing: Space.sm) {
                Image(systemName: "timer")
                Text("Set a timer")
            }
            .font(Chrome.label)
            .foregroundStyle(hovered.value ? Theme.text : Theme.tertiary)
            .padding(.horizontal, Space.sm)
            .frame(height: Size.importLine)
            .background(hovered.value ? Theme.toolHover : .clear, in: RoundedRectangle(cornerRadius: Radius.chip))
            .contentShape(RoundedRectangle(cornerRadius: Radius.chip))
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .frame(maxWidth: .infinity, alignment: .leading)
        .storyID(StoryID.Composer.setTimer) { use() }
        .transition(.opacity)
    }
}

/// At the top of a chat's right side, by the message rail, once its reminder comes: its note on
/// hover, a click clears it.
struct ReminderDot: View {
    let chat: Chat

    var body: some View {
        if chat.reminderDue, let reminder = chat.reminder {
            Button { chat.clearReminder() } label: {
                Circle()
                    .fill(Theme.danger)
                    .frame(width: Size.Reminder.dot, height: Size.Reminder.dot)
                    .frame(width: Size.Reminder.target, height: Size.Reminder.target)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tip(ChatReminders.note(reminder))
            .accessibilityLabel(Text("Clear reminder"))
            .storyID(StoryID.Transcript.reminder) { chat.clearReminder() }
            .transition(.opacity)
        }
    }
}

/// A box's chats' reminders, kept on this Mac by the box's chat id (a box window's tabs come
/// from the box, not from this Mac's saved tabs).
@MainActor
enum BoxReminders {
    private static func key(_ alias: String) -> String { "boxReminders." + alias }

    private static func all(_ alias: String) -> [String: ChatReminder] {
        UserDefaults.standard.data(forKey: key(alias)).flatMap { try? JSONDecoder().decode([String: ChatReminder].self, from: $0) } ?? [:]
    }

    /// The chat's reminder now, kept (or let go).
    static func keep(_ chat: Chat) {
        guard Workspace.persists(URL(fileURLWithPath: "/")), let services = chat.services as? BoxChatServices, !services.mirror,
            let id = services.chatId
        else { return }
        let alias = services.connection.alias
        var kept = all(alias)
        kept[id] = chat.reminder
        if kept.isEmpty {
            UserDefaults.standard.removeObject(forKey: key(alias))
        } else {
            UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: key(alias))
        }
    }

    static func kept(alias: String, id: String) -> ChatReminder? {
        guard Workspace.persists(URL(fileURLWithPath: "/")) else { return nil }
        return all(alias)[id]
    }
}

extension StoryID.Transcript {
    /// A come reminder's dot at the top of the chat's right side.
    package static let reminder = StoryID(.transcript, "reminder")
    /// A reminder still to come: its line over the transcript's top ("Back to this at …"), and
    /// its Clear (`.cancel`).
    package static let reminderBanner = StoryID(.transcript, "reminder.pending")
}

extension StoryID.Composer {
    /// "Set a timer", under an answer to an ETA question.
    package static let setTimer = StoryID(.composer, "settimer")
    /// The hourglass by the composer: its time left (`.remindsIn`) and its dot (`.reminder`).
    package static let reminder = StoryID(.composer, "reminder")
}

