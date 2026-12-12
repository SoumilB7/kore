import Foundation

public struct PlanLimitHit: Sendable, Equatable {
    public let resetsAt: Date?

    public init(resetsAt: Date?) {
        self.resetsAt = resetsAt
    }

    public static func claude(_ said: String?, rejected: Date?, now: Date = Date(), timeZone: TimeZone = .current) -> PlanLimitHit? {
        guard let said, namesLimit(said) else { return nil }
        if let rejected { return PlanLimitHit(resetsAt: rejected) }
        if let bar = said.lastIndex(of: "|"), let epoch = Double(said[said.index(after: bar)...].trimmingCharacters(in: .whitespaces)) {
            return PlanLimitHit(resetsAt: Date(timeIntervalSince1970: epoch))
        }
        return PlanLimitHit(resetsAt: claudeReset(said, now: now, timeZone: timeZone))
    }

    public static func claudeRejected(_ event: JSONValue) -> Date? {
        let info = event["rate_limit_info"]
        guard info?["status"]?.string == "rejected", let seconds = info?["resetsAt"]?.double else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    static func claudeReset(_ said: String, now: Date, timeZone: TimeZone) -> Date? {
        let pattern =
            /(?i)resets?\s+(?:at\s+)?(?:(?<month>[a-z]{3,9})\s+(?<day>\d{1,2})(?:st|nd|rd|th)?,?\s+(?:at\s+)?)?(?<hour>\d{1,2})(?::(?<minute>\d{2}))?\s*(?<half>am|pm)(?:\s*\((?<zone>[^)]+)\))?/
        guard let match = said.firstMatch(of: pattern) else { return nil }
        let zone = match.zone.flatMap { TimeZone(identifier: String($0)) } ?? timeZone
        return time(
            hour: Int(match.hour), minute: match.minute.flatMap { Int($0) } ?? 0, half: String(match.half),
            month: match.month.map(String.init), day: match.day.flatMap { Int($0) }, year: nil, zone: zone, now: now)
    }

    static func namesLimit(_ said: String) -> Bool {
        said.range(
            of: #"\b(?!rate\b)[a-z]+\s+limit\b|hit your limit|limit reached"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func codex(_ error: JSONValue?, now: Date = Date(), timeZone: TimeZone = .current) -> PlanLimitHit? {
        guard let error else { return nil }
        let message = error["message"]?.string ?? error.string ?? ""
        let info = error["codexErrorInfo"]
        let flagged = info?.string == "usageLimitExceeded" || info?.object?["usageLimitExceeded"] != nil
        guard flagged || message.range(of: #"usage limit|usage_limit_reached"#, options: [.regularExpression, .caseInsensitive]) != nil
        else { return nil }
        var sources = [error]
        if let brace = message.firstIndex(of: "{"), let body = try? JSONValue.parse(Data(message[brace...].utf8)) { sources.append(body) }
        for source in sources {
            if let at = find("resets_at", in: source) ?? find("resetsAt", in: source), let seconds = at.double {
                return PlanLimitHit(resetsAt: Date(timeIntervalSince1970: seconds))
            }
            if let wait = find("resets_in_seconds", in: source)?.double {
                return PlanLimitHit(resetsAt: now.addingTimeInterval(wait))
            }
        }
        return PlanLimitHit(resetsAt: codexReset(message, now: now, timeZone: timeZone))
    }

    static func codexReset(_ message: String, now: Date, timeZone: TimeZone) -> Date? {
        let at =
            /(?i)try again at\s+(?:(?<month>[a-z]{3,9})\s+(?<day>\d{1,2})(?:st|nd|rd|th)?,?\s+(?:(?<year>\d{4})\s+)?)?(?<hour>\d{1,2}):(?<minute>\d{2})\s*(?<half>am|pm)?/
        if let match = message.firstMatch(of: at) {
            return time(
                hour: Int(match.hour), minute: Int(match.minute) ?? 0, half: match.half.map(String.init),
                month: match.month.map(String.init), day: match.day.flatMap { Int($0) }, year: match.year.flatMap { Int($0) },
                zone: timeZone, now: now)
        }
        guard let range = message.range(of: #"(?i)try again in\s+[^.]*"#, options: .regularExpression) else { return nil }
        var seconds = 0.0
        for part in message[range].matches(of: /(?i)(\d+)\s*(day|hour|hr|minute|min|second|sec)s?/) {
            let n = Double(part.output.1) ?? 0
            switch part.output.2.lowercased() {
            case "day": seconds += n * 86_400
            case "hour", "hr": seconds += n * 3600
            case "minute", "min": seconds += n * 60
            default: seconds += n
            }
        }
        return seconds > 0 ? now.addingTimeInterval(seconds) : nil
    }

    static func time(
        hour: Int?, minute: Int, half: String?, month: String?, day: Int?, year: Int?, zone: TimeZone, now: Date
    ) -> Date? {
        guard var hour, hour <= 23, minute <= 59 else { return nil }
        if let half = half?.lowercased() {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (half == "pm" ? 12 : 0)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var parts = calendar.dateComponents([.year, .month, .day], from: now)
        parts.hour = hour
        parts.minute = minute
        if let month {
            guard let index = monthIndex(month), let day else { return nil }
            parts.month = index
            parts.day = day
            if let year { parts.year = year }
            guard var date = calendar.date(from: parts) else { return nil }
            if year == nil, date < now.addingTimeInterval(-86_400), let next = calendar.date(byAdding: .year, value: 1, to: date) {
                date = next
            }
            return date
        }
        guard let today = calendar.date(from: parts) else { return nil }
        return today > now ? today : calendar.date(byAdding: .day, value: 1, to: today)
    }

    private static func monthIndex(_ name: String) -> Int? {
        let names = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        return names.firstIndex(of: String(name.lowercased().prefix(3))).map { $0 + 1 }
    }

    private static func find(_ key: String, in value: JSONValue) -> JSONValue? {
        if let object = value.object {
            if let found = object[key], found != .null { return found }
            for child in object.values { if let found = find(key, in: child) { return found } }
        }
        for child in value.array ?? [] { if let found = find(key, in: child) { return found } }
        return nil
    }
}

extension PlanLimits {
    public func blocked(now: Date) -> PlanBlock {
        let spent = bars.filter { $0.used >= 100 && ($0.resetsAt.map { $0 > now } ?? true) }
        guard !spent.isEmpty else { return .clear }
        return .limited(until: spent.compactMap(\.resetsAt).max())
    }
}

public enum PlanBlock: Sendable, Equatable {
    case clear
    case limited(until: Date?)
}
