import AppKit
import HostClient
import KoreModel
import LinkProtocol
import src
import SwiftUI

@MainActor
package enum ChatReminders {
    static let picks: [(title: String, at: (Date) -> Date)] = [
        ("15 min", { $0.addingTimeInterval(15 * 60) }),
        ("30 min", { $0.addingTimeInterval(30 * 60) }),
        ("1 h", { $0.addingTimeInterval(3600) }),
        ("2 h", { $0.addingTimeInterval(2 * 3600) }),
        ("4 h", { $0.addingTimeInterval(4 * 3600) }),
        ("Tomorrow 9:00", { tomorrowNine(after: $0) }),
    ]

    static func install() {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Reminders.shared.clockMoved() }
        }
        NotificationCenter.default.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Reminders.shared.clockMoved() }
        }
    }

    static func clearRow(_ chat: Chat) -> String? {
        guard let reminder = chat.reminder else { return nil }
        return chat.reminderDue ? "\(note(reminder)) · Clear" : "Back to this at \(when(reminder.at)) · Clear"
    }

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

    static func tomorrowNine(after now: Date, calendar: Calendar = .current) -> Date {
        let day = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
    }

    package static func when(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let next = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: next) { return "tomorrow \(time)" }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) + " " + time
    }

    package static func tip(_ chat: Chat?) -> String? {
        guard let chat, let reminder = chat.reminder else { return nil }
        guard chat.reminderDue else { return "Reminds you at \(when(reminder.at))" }
        return note(reminder)
    }

    static func note(_ reminder: ChatReminder) -> String {
        let from: String? = if case .chat(let name) = reminder.setBy { "from \(name)" } else { nil }
        return [reminder.note ?? "Reminder", from].compactMap { $0 }.joined(separator: " · ")
    }

    static func due(_ tab: ChatTab) -> Bool {
        if tab.agent == nil, tab.chat?.reminderDue == true { return true }
        return tab.board?.orderedChats.contains { $0.reminderDue } == true
    }
}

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

struct ReminderButton: View {
    let chat: Chat
    let window: () -> NSWindow?
    let composerTop: () -> CGFloat
    var inBar = false
    @StateObject private var hovered = Local(false)
    @StateObject private var frame = Held<CGRect>(.zero)

    private func click() {
        let window = window()
        guard let window, let content = window.contentView else { return ChatReminders.ask(chat, in: window) }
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

@MainActor
enum BoxReminders {
    static func keep(_ chat: Chat) {
        guard let services = chat.services as? BoxChatServices, !services.mirror, let id = services.chatId else { return }
        if BoxLayouts.active(services.connection.alias) {
            let args = ControlArgs(chatId: id, reminder: chat.reminder.map(LinkReminder.init))
            Task { _ = await services.connection.command { HostWire.command(id: $0, .control(.chatReminder, args)) } }
            return
        }
        guard Workspace.persists(URL(fileURLWithPath: "/")) else { return }
        put(chat.reminder, alias: services.connection.alias, id: id)
    }

    static func everything(_ alias: String) -> [String: ChatReminder] {
        guard Workspace.persists(URL(fileURLWithPath: "/")) else { return [:] }
        return KeptReminders.all(alias)
    }

    static func replace(_ alias: String, with kept: [String: ChatReminder]) {
        guard Workspace.persists(URL(fileURLWithPath: "/")) else { return }
        KeptReminders.replace(alias, with: kept)
    }

    static func put(_ reminder: ChatReminder?, alias: String, id: String) {
        guard Workspace.persists(URL(fileURLWithPath: "/")) else { return }
        KeptReminders.keep(reminder, id: id, alias: alias)
    }

    static func kept(alias: String, id: String) -> ChatReminder? {
        guard Workspace.persists(URL(fileURLWithPath: "/")) else { return nil }
        return KeptReminders.kept(alias: alias, id: id)
    }
}

extension StoryID.Transcript {
    package static let reminder = StoryID(.transcript, "reminder")
    package static let reminderBanner = StoryID(.transcript, "reminder.pending")
}

extension StoryID.Composer {
    package static let reminder = StoryID(.composer, "reminder")
}
