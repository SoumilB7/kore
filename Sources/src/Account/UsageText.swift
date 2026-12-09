import Foundation
import KoreCore

package enum UsageText {
    package static func percent(_ used: Double) -> String { "\(Int(max(used, 0).rounded(.down)))%" }

    package static func fraction(_ used: Double) -> Double { min(max(used / 100, 0), 1) }

    package static func places(_ share: KoreShare) -> String? {
        let boxes = share.boxes
        guard !boxes.isEmpty else { return nil }
        let here = max(0, share.kore - boxes.reduce(0) { $0 + $1.points })
        return (["This Mac " + kore(here)] + boxes.map { "\($0.box) " + kore($0.points) }).joined(separator: " · ")
    }

    package static func kore(_ points: Double) -> String {
        points <= 0 ? "~0%" : points < 1 ? "<1%" : "~\(Int(points.rounded()))%"
    }

    package static func inKore(_ points: Double) -> String { kore(points) + " in Kore" }

    package static let notStarted = "Starts with your next message"

    package static func resets(_ bar: PlanLimit, now: Date) -> String {
        bar.idle == true ? notStarted : resets(bar.resetsAt, now: now)
    }

    package static func resetsAt(_ bar: PlanLimit, now: Date) -> String {
        bar.idle == true ? notStarted : resetsAt(bar.resetsAt, now: now)
    }

    package static func resets(_ date: Date?, now: Date) -> String {
        let short = resetsShort(date, now: now)
        return short.isEmpty ? "" : short == "now" ? "Resets soon" : "Resets in \(short)"
    }

    package static func resetsShort(_ date: Date?, now: Date) -> String {
        guard let date else { return "" }
        let seconds = date.timeIntervalSince(now)
        if seconds < 60 { return "now" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes)m" }
        let hours = Int((seconds / 3600).rounded())
        if hours < 24 { return "\(hours)h" }
        return "\(Int((seconds / 86400).rounded()))d"
    }

    package static func resetsAt(_ date: Date?, now: Date, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent)
        -> String
    {
        guard let date else { return "" }
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let time = date.formatted(style.hour().minute())
        if calendar.isDate(date, inSameDayAs: now) { return "Resets today \(time)" }
        let week = calendar.date(byAdding: .day, value: 7, to: calendar.startOfDay(for: now)) ?? now
        if date > now, date < week { return "Resets \(date.formatted(style.weekday(.abbreviated))) \(time)" }
        return "Resets \(date.formatted(style.month(.abbreviated).day()))"
    }

    package static func stamp(_ readAt: Date?, now: Date) -> String? {
        guard let readAt else { return nil }
        let minutes = Int(now.timeIntervalSince(readAt) / 60)
        if minutes < 1 { return nil }
        if minutes < 60 { return "as of \(minutes) min ago" }
        if minutes < 24 * 60 { return "as of \(minutes / 60) h ago" }
        return "as of \(minutes / (24 * 60)) d ago"
    }

    package static func who(_ account: PlanAccount) -> String {
        let email = account.email ?? ""
        let org = account.organization.flatMap { distinct($0, from: email) ? $0 : nil }
        return [email, org ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    package static func distinct(_ org: String, from email: String) -> Bool {
        let org = org.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let email = email.lowercased()
        return !org.isEmpty && org != email && org != email + "'s organization"
    }

    package static func label(_ title: String) -> String {
        var label = title
        if let open = label.range(of: " ("), let close = label[open.upperBound...].firstIndex(of: ")") {
            label.removeSubrange(open.lowerBound...close)
        }
        if label.hasSuffix(" limit") {
            label.removeLast(" limit".count)
        } else if let limit = label.range(of: " limit · ") {
            label.replaceSubrange(limit, with: " · ")
        }
        return label.isEmpty ? title : label
    }

    package static func expires(_ date: Date?, now: Date, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent)
        -> String
    {
        guard let date else { return "Does not expire" }
        guard date != PlanReset.unreadable else { return "Expiration unavailable" }
        if date.timeIntervalSince(now) < 7 * 86400 {
            let short = resetsShort(date, now: now)
            return short == "now" ? "Expires soon" : "Expires in \(short)"
        }
        return "Expires " + day(date, now: now, calendar: calendar, locale: locale, weekday: false)
    }

    package static func expiresAt(_ date: Date?, now: Date, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent)
        -> String
    {
        guard let date, date != PlanReset.unreadable else { return expires(date, now: now) }
        return "Expires " + day(date, now: now, calendar: calendar, locale: locale, weekday: true)
    }

    private static func day(_ date: Date, now: Date, calendar: Calendar, locale: Locale, weekday: Bool) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        var day = style.month(.abbreviated).day()
        if !calendar.isDate(date, equalTo: now, toGranularity: .year) { day = day.year() }
        return [weekday ? date.formatted(style.weekday(.abbreviated)) : nil, date.formatted(day), date.formatted(style.hour().minute())]
            .compactMap { $0 }.joined(separator: ", ")
    }

    package static let nothingFromKore = "Nothing from Kore in this window."
    package static let noBreakdown = "No breakdown for this limit."
    package static let untitled = "Untitled chat"

    package static let resetting = "Resetting your usage…"
    package static let didReset = "Usage reset."

    package static func said(_ outcome: PlanResetOutcome) -> String? {
        switch outcome {
        case .reset: nil
        case .nothingToReset: "Your usage does not need a reset right now."
        case .noCredit: "No usage limit resets are available."
        case .alreadyRedeemed: "That reset is no longer available."
        case .other: "Couldn't reset usage. Please try again."
        }
    }

    package static func resetFailed(_ error: any Error) -> String {
        PlanReading.reason(of: error).map { "Couldn't reset usage: \($0)" } ?? "Couldn't reset usage. Please try again."
    }

    package static func extras(_ extras: [PlanExtra]) -> String {
        extras.map { [$0.key, $0.value].compactMap { $0 }.joined(separator: " ") }.joined(separator: " · ")
    }
}

extension PlanReading {
    package static func reason(of error: any Error) -> String? {
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        guard let line = message.split(whereSeparator: \.isNewline).first.map(String.init),
            !line.hasPrefix("{"), !line.hasPrefix("[")
        else { return nil }
        return line
    }
}
