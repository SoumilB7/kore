import Foundation
import KoreCore

/// Who a message came from when it wasn't typed in this Mac's composer: another chat through
/// Arsenal (`chat`), or Kore (`report`): a report of a chat's work for this one, or Kore's wake
/// message carrying several (`reports`). The CLI reads the text as it is; only the view shows
/// the sender (a tag on the box, or a chip per report in place of a box).
package struct MessageSender: Codable, Equatable, Sendable {
    package enum Kind: String, Codable, Sendable { case chat, report }

    /// How the work a report tells of ended, in the words the CLI reads.
    package enum Outcome: String, Codable, Sendable, CaseIterable {
        /// Its turn ended with nothing queued: it may only have paused (for a build, say).
        case endedTurn = "ended its turn"
        case stopped
        case waitingOnCard = "waiting on a card"
        case cliEnded = "its CLI ended"
    }

    package var kind: Kind
    /// The sending chat across a relaunch: a box chat's id there, else its CLI session's id, else
    /// this run's id (`Workspace.openerKey`'s idea). A wake's: "kore".
    package var key: String
    package var name: String
    /// Its short id, as agents read it.
    package var short: String
    package var at: Date
    package var outcome: Outcome?
    /// A report's last line: the chat's answer's, a card's title, or why its CLI ended. Whole
    /// (up to `lastKept`): the chip shows it in full under the pointer; the CLI reads it cut.
    package var last: String?
    /// A wake's reports, one chip each.
    package var reports: [MessageSender]?
    /// The box the sending chat runs on (its alias); nil: this Mac.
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

    /// The most of a report's last line the CLI reads, \u{2026} included.
    package static let lastMax = 80

    /// The most of a report's last line kept for its chip.
    package static let lastKept = 400

    /// One report as the parent's agent reads it: the other chat, how its work ended, its last
    /// line when there is one, and how to read the rest.
    package static func reportItem(title: String, short: String, outcome: Outcome, last: String?) -> String {
        let last = cut(last).map { " · \u{201C}\($0)\u{201D}" } ?? ""
        return "\u{201C}\(title)\u{201D} (\(short)) \(outcome.rawValue)\(last) · kore_read_chat \(short)"
    }

    /// A single report as a line of its own (Kore's words).
    package static func reportLine(title: String, short: String, outcome: Outcome, last: String?) -> String {
        "From Kore: " + reportItem(title: title, short: short, outcome: outcome, last: last)
    }

    /// This report's line, without "From Kore: ".
    package var item: String? {
        guard kind == .report, let outcome else { return nil }
        return Self.reportItem(title: name, short: short, outcome: outcome, last: last)
    }

    /// The one message that wakes an idle chat for its pending reports.
    package static func wakeText(_ reports: [MessageSender]) -> String {
        ([KoreReportWords.wakeHead] + reports.compactMap(\.item)).joined(separator: "\n")
    }

    /// `text` trimmed to one line of at most `max` characters, cut with \u{2026}; nil when empty.
    package static func cut(_ text: String?, max: Int = lastMax) -> String? {
        guard let text else { return nil }
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        return line.count <= max ? line : String(line.prefix(max - 1)) + "\u{2026}"
    }

    /// An answer's last line that has any text, trimmed, whole up to `lastKept`.
    package static func lastLine(of answer: String?) -> String? {
        cut(answer?.split(whereSeparator: \.isNewline).last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init), max: lastKept)
    }

    /// Where the sender is, seen from a chat on `viewer` (a box's alias; nil: this Mac): the same
    /// device, this Mac, or a box.
    package enum Place: Equatable, Sendable {
        case same, mac
        case box(String)
    }

    package func place(seenFrom viewer: String?) -> Place {
        if device == viewer || isService { return .same }
        return device.map { .box($0) } ?? .mac
    }

    /// One report from its line (`reportItem`), keyed by its short id.
    package static func report(item: String, at: Date = Date()) -> MessageSender? {
        guard let parts = KoreReportWords.parse(item), let outcome = Outcome(rawValue: parts.outcome) else { return nil }
        return MessageSender(kind: .report, key: parts.short, name: parts.title, short: parts.short, at: at, outcome: outcome, last: parts.last)
    }

    /// The sender a message in Kore's words is, when Kore kept no record of it: a wake with its
    /// reports, or a single report.
    package static func report(in text: String, at: Date = Date()) -> MessageSender? {
        guard let lines = KoreReportWords.lines(text) else { return nil }
        let reports = lines.compactMap { report(item: $0, at: at) }
        guard reports.count == lines.count else { return nil }
        if text.hasPrefix(KoreReportWords.wakeHead + "\n") { return wake(reports, at: at) }
        return reports.first
    }

    /// Kore's wake message's sender, carrying `reports`.
    package static func wake(_ reports: [MessageSender], at: Date = Date()) -> MessageSender {
        MessageSender(kind: .report, key: "kore", name: "Kore", short: "kore", at: at, reports: reports)
    }

    /// A service (`allow <name> --service`), sending with no chat in the middle. Its messages
    /// reach the CLI as "From service <name>: …" (`serviceText`); its tag is the chat's record's,
    /// by the message's id (kept on the Mac and on a box, and carried from a box to the Mac with
    /// the message), never read from the text. Always on the chat's own device: a service sends
    /// only on its own machine.
    package static func service(_ name: String, at: Date = Date()) -> MessageSender {
        MessageSender(kind: .chat, key: serviceKey + name, name: name, short: "service", at: at)
    }

    static let serviceKey = "service:"
    static let serviceLead = "From service "

    package var isService: Bool { kind == .chat && key.hasPrefix(Self.serviceKey) }

    /// A service's message as its chat's CLI reads it.
    package static func serviceText(_ name: String, _ text: String) -> String { serviceLead + name + ": " + text }

    /// Whether a line of a message starts as a service's does ("From service <name>: ", any case,
    /// any invisible characters before it): only a service's own lead may, so nothing else reads
    /// to the model as a service's, wherever in the message, behind a helper's rule or not. Words
    /// that only begin so ("From service logs, …") are no lead. Its tag comes only from the
    /// chat's record by the message's id.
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

    /// The chips a Kore message shows: a wake's reports, or the one report it is.
    package var chips: [MessageSender] { kind == .report ? reports ?? [self] : [] }

    /// What a message's box shows: a helper's ground rule left out (`HelperRule`), and a chat's
    /// "From <its name>: " lead (its tag says it), with or without quotes around the name, in any
    /// case. Only the view uses it: the CLI, copy, fork and edit keep the real text.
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

/// Who sent a message, as the transcript's features ask it (one answer for all of them): the
/// owner (typed here, or a peer session), another chat (an orchestrator's ask: a turn in the
/// message rail, but not the owner's for ↑ recall or the pinned header), or Kore (a report or a
/// wake: only chips, in none of rail, recall, header, rollback, title or search).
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

    /// A message row the rail marks and a rollback can go back to: not Kore's.
    package var isTurnMessage: Bool { sentBy != .kore }

    /// The owner's own message: ↑ recall and the pinned header.
    package var isOwners: Bool { sentBy == .owner }

    /// A row drawn as report chips: a Kore message, or a delivered report's row.
    package var isReportRow: Bool { sentBy == .kore && (kind == .user || kind == .notice) }
}
