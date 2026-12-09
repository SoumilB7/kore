import Foundation

/// Reminders through Arsenal (the owner via Kore-main, 2026-11-30): a chat's agent sets a chat's
/// one reminder, 1 min to 7 days off, as the user sets one; a new one replaces the old. When it's
/// due the chat shows its dot, for the user: nothing is sent to the chat, so no agent wakes. A
/// reminder the user set stays the user's.
extension Chat {
    static let remindShortest: TimeInterval = 60
    static let remindLongest: TimeInterval = 7 * 24 * 3600
    package static let remindNoteMax = 200

    static let remindWhenLine = "Say when: after (45m, 2h, 1h30m, 1d) or at (17:30, or an ISO time like 2026-12-01T09:00)."
    static let remindRangeLine = "A reminder is 1 min to 7 days off."

    /// The time `after` (a span: "45m", "1h30m") or `at` (a clock time today, or tomorrow once it's
    /// passed: "17:30", "5pm"; or an ISO date and time) names from `now`, or why not.
    static func remindTime(after: String?, at: String?, now: Date, calendar: Calendar = .current) -> Result<Date, ArsenalRefusal> {
        let after = after?.trimmingCharacters(in: .whitespaces).nonEmpty
        let at = at?.trimmingCharacters(in: .whitespaces).nonEmpty
        let date: Date
        switch (after, at) {
        case (nil, nil): return .failure(.init(remindWhenLine))
        case (.some, .some): return .failure(.init("Say after or at, not both."))
        case (let span?, nil):
            guard let seconds = remindSpan(span) else { return .failure(.init("“\(span.prefix(40))” isn't a span. " + remindWhenLine)) }
            date = now.addingTimeInterval(seconds)
        case (nil, let time?):
            guard let found = remindClock(time, now: now, calendar: calendar) ?? remindISO(time, calendar: calendar) else {
                return .failure(.init("“\(time.prefix(40))” isn't a time. " + remindWhenLine))
            }
            date = found
        }
        let off = date.timeIntervalSince(now)
        if off <= 0 { return .failure(.init("That time has passed. " + remindRangeLine)) }
        if off < remindShortest { return .failure(.init("That's under a minute away. " + remindRangeLine)) }
        if off > remindLongest { return .failure(.init("That's more than 7 days away. " + remindRangeLine)) }
        return .success(date)
    }

    /// Seconds a span names: one or more number-and-unit parts ("45m", "1h30m", "2 hours", "1d").
    static func remindSpan(_ text: String) -> TimeInterval? {
        let units: [String: TimeInterval] = [
            "s": 1, "sec": 1, "secs": 1, "second": 1, "seconds": 1, "m": 60, "min": 60, "mins": 60, "minute": 60, "minutes": 60,
            "h": 3600, "hr": 3600, "hrs": 3600, "hour": 3600, "hours": 3600, "d": 86400, "day": 86400, "days": 86400,
            "w": 604_800, "week": 604_800, "weeks": 604_800,
        ]
        var rest = Substring(text.lowercased().filter { !$0.isWhitespace })
        var total: TimeInterval = 0
        guard !rest.isEmpty else { return nil }
        while !rest.isEmpty {
            let number = rest.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
            rest = rest.dropFirst(number.count)
            let unit = rest.prefix { $0.isLetter }
            rest = rest.dropFirst(unit.count)
            guard let value = Double(number), let per = units[String(unit)] else { return nil }
            total += value * per
        }
        return total
    }

    /// A clock time, the next one from `now`: "17:30", "9:05", "5pm", "5:30 pm".
    static func remindClock(_ text: String, now: Date, calendar: Calendar) -> Date? {
        var t = text.lowercased().filter { !$0.isWhitespace }
        var half: Int?
        for (suffix, add) in [("am", 0), ("pm", 12)] where t.hasSuffix(suffix) {
            t.removeLast(2)
            half = add
        }
        let parts = t.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
            parts[0].count <= 2, parts.count == 1 ? half != nil : parts[1].count == 2,
            var hour = Int(parts[0]), let minute = parts.count == 2 ? Int(parts[1]) : 0, minute < 60
        else { return nil }
        if let half {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + half
        }
        guard hour < 24 else { return nil }
        return calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, second: 0), matchingPolicy: .nextTime)
    }

    /// An ISO date and time: with its zone ("2026-12-01T09:00:00Z", "…+05:30"), or without (this
    /// Mac's).
    static func remindISO(_ text: String, calendar: Calendar) -> Date? {
        let zoned = ISO8601DateFormatter()
        if let date = zoned.date(from: text) { return date }
        zoned.formatOptions.insert(.withFractionalSeconds)
        if let date = zoned.date(from: text) { return date }
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.calendar = calendar
        local.timeZone = calendar.timeZone
        for format in ["yyyy-MM-dd'T'HH:mmXXXXX", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            local.dateFormat = format
            if let date = local.date(from: text) { return date }
        }
        return nil
    }

    /// When a reminder is, as a line says it: "17:30", "tomorrow 09:00", "Thu 3 Dec 09:00".
    package static func remindShown(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "HH:mm"
        let time = f.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) { return "tomorrow " + time }
        f.dateFormat = "EEE d MMM HH:mm"
        return f.string(from: date)
    }

    /// How far off: "in 45 min", "in 2 h 5 min", "in 3 d 4 h"; "due" once it's passed.
    package static func remindIn(_ date: Date, now: Date) -> String {
        let minutes = Int((date.timeIntervalSince(now) / 60).rounded())
        guard minutes > 0 else { return "due" }
        if minutes < 60 { return "in \(minutes) min" }
        let (hours, mins) = (minutes / 60, minutes % 60)
        if hours < 24 { return "in \(hours) h" + (mins > 0 ? " \(mins) min" : "") }
        let (days, hrs) = (hours / 24, hours % 24)
        return "in \(days) d" + (hrs > 0 ? " \(hrs) h" : "")
    }

    private func remindName(_ mine: Bool) -> String { mine ? "this chat" : "“\(title)”" }

    /// The user's own reminder: an agent neither replaces nor clears it.
    static func remindOwnersLine(_ reminder: ChatReminder, now: Date) -> String {
        "The user set this chat's reminder (for \(remindShown(reminder.at, now: now))): only they change it."
    }

    /// Sets this chat's reminder for an agent, `by` naming the chat that sets it (its tip says
    /// "set by" it); replaces one an agent set. The note is its first line, `remindNoteMax` at most.
    /// `mine`: the caller's own chat, said as "this chat" (its title may be changing).
    package func arsenalRemind(after: String?, at: String?, note: String?, by: String, mine: Bool = false) -> Result<String, ArsenalRefusal> {
        switch Self.arsenalReminder(reminder, after: after, at: at, note: note, by: by, name: remindName(mine), now: reminders.clock.now) {
        case .failure(let why): return .failure(why)
        case .success(let (set, line)):
            remind(at: set.at, note: set.note, by: set.setBy)
            return .success(line)
        }
    }

    /// Clears the reminder an agent set on this chat.
    package func arsenalUnremind(mine own: Bool = false) -> Result<String, ArsenalRefusal> {
        let outcome = Self.arsenalUnreminder(reminder, name: remindName(own), now: reminders.clock.now)
        if case .success = outcome, reminder != nil { clearReminder() }
        return outcome
    }

    /// The reminder an agent sets on a chat that has `current` (named `name` in the line), and
    /// the line; or why not. As `arsenalRemind`, for a chat whose reminder is kept elsewhere (a
    /// box's chat record).
    package static func arsenalReminder(
        _ current: ChatReminder?, after: String?, at: String?, note: String?, by: String, name: String, now: Date, calendar: Calendar = .current
    ) -> Result<(ChatReminder, String), ArsenalRefusal> {
        let note = ChatReminder.line(note)
        if let note, note.count > remindNoteMax { return .failure(.init("A note is \(remindNoteMax) characters at most.")) }
        if let current, current.setBy == .user { return .failure(.init(remindOwnersLine(current, now: now))) }
        let date: Date
        switch remindTime(after: after, at: at, now: now, calendar: calendar) {
        case .failure(let why): return .failure(why)
        case .success(let found): date = found
        }
        var line = "Reminder on \(name) for \(remindShown(date, now: now, calendar: calendar)) (\(remindIn(date, now: now)))" + (note.map { ": " + $0 } ?? "") + "."
        if let current { line += " It replaces the one for \(remindShown(current.at, now: now, calendar: calendar))." }
        return .success((ChatReminder(at: date, note: note, setBy: .chat(by)), line + " When it's due, its tab shows a dot for the user; nothing is sent to the chat."))
    }

    /// Clearing the reminder an agent set on a chat that has `current`: the line, or why not.
    package static func arsenalUnreminder(_ current: ChatReminder?, name: String, now: Date) -> Result<String, ArsenalRefusal> {
        guard let current else { return .success(name == "this chat" ? "This chat has no reminder." : "\(name) has no reminder.") }
        if current.setBy == .user { return .failure(.init(remindOwnersLine(current, now: now))) }
        return .success("Reminder on \(name) for \(remindShown(current.at, now: now)) cleared.")
    }
}

extension String {
    fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}
