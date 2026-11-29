import Foundation

/// Kore's own words to a chat about other chats' work (`MessageSender.reportItem`): a wake
/// message ("From Kore: reports" and one line per report) or one report line. A message in these
/// words is Kore's, never the owner's: History's search leaves it out, as the transcript does.
public enum KoreReportWords {
    /// A wake message's first line.
    public static let wakeHead = "From Kore: reports"

    /// One report: "“Chats” (ebf51ea0) ended its turn · “…” · kore_read_chat ebf51ea0".
    static let item = try? NSRegularExpression(
        pattern: "^\u{201C}(.*)\u{201D} \\(([0-9a-f]{8})\\) (ended its turn|stopped|waiting on a card|its CLI ended)(?: · \u{201C}(.*)\u{201D})? · kore_read_chat ([0-9a-f]{8})$")

    /// The parts of one report line: title, short id, outcome and last line.
    public static func parse(_ line: String) -> (title: String, short: String, outcome: String, last: String?)? {
        guard let item, !line.contains("\n") else { return nil }
        guard let match = item.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        func group(_ i: Int) -> String? { Range(match.range(at: i), in: line).map { String(line[$0]) } }
        guard let title = group(1), let short = group(2), short == group(5), let outcome = group(3) else { return nil }
        return (title, short, outcome, group(4))
    }

    /// The report lines a message carries: a wake's, or a single "From Kore: <report>"; nil
    /// when it isn't in Kore's words.
    public static func lines(_ text: String) -> [String]? {
        if text.hasPrefix(wakeHead + "\n") {
            let lines = text.dropFirst(wakeHead.count + 1).split(separator: "\n").map(String.init)
            return !lines.isEmpty && lines.allSatisfy { parse($0) != nil } ? lines : nil
        }
        let lead = "From Kore: "
        guard text.hasPrefix(lead), parse(String(text.dropFirst(lead.count))) != nil else { return nil }
        return [String(text.dropFirst(lead.count))]
    }

    /// A message in Kore's report words.
    public static func isKore(_ text: String) -> Bool { lines(text) != nil }
}
