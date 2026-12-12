import Foundation
import KoreCore

package struct MessageSender: Codable, Equatable, Sendable {
    package enum Kind: String, Codable, Sendable { case chat, report }

    package enum Outcome: String, Codable, Sendable, CaseIterable {
        case endedTurn = "ended its turn"
        case stopped
        case waitingOnCard = "waiting on a card"
        case cliEnded = "its CLI ended"
    }

    package var kind: Kind
    package var key: String
    package var name: String
    package var short: String
    package var at: Date
    package var outcome: Outcome?
    package var last: String?
    package var reports: [MessageSender]?
    package var device: String?

    package init(
        kind: Kind, key: String, name: String, short: String, at: Date = Date(), outcome: Outcome? = nil, last: String? = nil,
        reports: [MessageSender]? = nil, device: String? = nil
    ) {
        self.device = device
        self.kind = kind
        self.key = key
        self.name = name
        self.short = short
        self.at = at
        self.outcome = outcome
        self.last = last
        self.reports = reports
    }

    static let lastMax = 80

    static let lastKept = 400

    package static func reportItem(title: String, short: String, outcome: Outcome, last: String?) -> String {
        let last = cut(last).map { " · \u{201C}\($0)\u{201D}" } ?? ""
        return "\u{201C}\(title)\u{201D} (\(short)) \(outcome.rawValue)\(last) · kore_read_chat \(short)"
    }

    static func reportLine(title: String, short: String, outcome: Outcome, last: String?) -> String {
        "From Kore: " + reportItem(title: title, short: short, outcome: outcome, last: last)
    }

    package var item: String? {
        guard kind == .report, let outcome else { return nil }
        return Self.reportItem(title: name, short: short, outcome: outcome, last: last)
    }

    static func wakeText(_ reports: [MessageSender]) -> String {
        ([KoreReportWords.wakeHead] + reports.compactMap(\.item)).joined(separator: "\n")
    }

    package static func cut(_ text: String?, max: Int = lastMax) -> String? {
        guard let text else { return nil }
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        return line.count <= max ? line : String(line.prefix(max - 1)) + "\u{2026}"
    }

    package static func lastLine(of answer: String?) -> String? {
        cut(answer?.split(whereSeparator: \.isNewline).last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init), max: lastKept)
    }

    package enum Place: Equatable, Sendable {
        case same, mac
        case box(String)
    }

    package func place(seenFrom viewer: String?) -> Place {
        if device == viewer || isService { return .same }
        return device.map { .box($0) } ?? .mac
    }

    package static func report(item: String, at: Date = Date()) -> MessageSender? {
        guard let parts = KoreReportWords.parse(item), let outcome = Outcome(rawValue: parts.outcome) else { return nil }
        return MessageSender(kind: .report, key: parts.short, name: parts.title, short: parts.short, at: at, outcome: outcome, last: parts.last)
    }

    package static func report(in text: String, at: Date = Date()) -> MessageSender? {
        guard let lines = KoreReportWords.lines(text) else { return nil }
        let reports = lines.compactMap { report(item: $0, at: at) }
        guard reports.count == lines.count else { return nil }
        if text.hasPrefix(KoreReportWords.wakeHead + "\n") { return wake(reports, at: at) }
        return reports.first
    }

    package static func wake(_ reports: [MessageSender], at: Date = Date()) -> MessageSender {
        MessageSender(kind: .report, key: "kore", name: "Kore", short: "kore", at: at, reports: reports)
    }

    package static func service(_ name: String, at: Date = Date()) -> MessageSender {
        MessageSender(kind: .chat, key: serviceKey + name, name: name, short: "service", at: at)
    }

    static let serviceKey = "service:"
    static let serviceLead = "From service "

    package var isService: Bool { kind == .chat && key.hasPrefix(Self.serviceKey) }

    package static func serviceText(_ name: String, _ text: String) -> String { serviceLead + name + ": " + text }

    package static func serviceLed(_ text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).contains { line in
            let shown = Substring(String(String.UnicodeScalarView(line.unicodeScalars.drop { $0.properties.isWhitespace || $0.properties.generalCategory == .format })))
            guard shown.prefix(serviceLead.count).caseInsensitiveCompare(serviceLead) == .orderedSame else { return false }
            let rest = shown.dropFirst(serviceLead.count)
            guard let colon = rest.firstIndex(of: ":") else { return false }
            let name = rest[..<colon]
            return (1...64).contains(name.count)
                && name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
        }
    }

    package var chips: [MessageSender] { kind == .report ? reports ?? [self] : [] }

    package static func shownText(_ text: String, sender: MessageSender?) -> String {
        let text = sender?.kind == .report ? text : HelperRule.shown(text)
        guard let sender, sender.kind == .chat, !sender.name.isEmpty else { return text }
        if sender.isService {
            let lead = serviceText(sender.name, "")
            guard text.hasPrefix(lead) else { return text }
            let body = text.dropFirst(lead.count)
            return body.isEmpty ? text : String(body)
        }
        var rest = Substring(text)
        guard rest.prefix(5).caseInsensitiveCompare("From ") == .orderedSame else { return text }
        rest = rest.dropFirst(5)
        let opens: Set<Character> = ["\"", "\u{201C}", "'", "\u{2018}", "\u{00AB}"]
        let closes: Set<Character> = ["\"", "\u{201D}", "'", "\u{2019}", "\u{00BB}"]
        let quoted = rest.first.map(opens.contains) ?? false
        if quoted { rest = rest.dropFirst() }
        let name = sender.name
        guard rest.count >= name.count, rest.prefix(name.count).caseInsensitiveCompare(name) == .orderedSame else { return text }
        rest = rest.dropFirst(name.count)
        if quoted, let first = rest.first, closes.contains(first) { rest = rest.dropFirst() }
        guard rest.first == ":" else { return text }
        let body = rest.dropFirst().drop { $0.isWhitespace || $0.isNewline }
        return body.isEmpty ? text : String(body)
    }
}

package enum SentBy: Equatable, Sendable {
    case owner, chat, kore
}

extension TranscriptLog.Entry {
    package var sentBy: SentBy {
        switch sender?.kind {
        case .chat?: .chat
        case .report?: .kore
        case nil: .owner
        }
    }

    package var isTurnMessage: Bool { sentBy != .kore }

    package var isOwners: Bool { sentBy == .owner }

    package var isReportRow: Bool { sentBy == .kore && (kind == .user || kind == .notice) }
}
