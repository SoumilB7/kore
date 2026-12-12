import Foundation

public enum KoreReportWords {
    public static let wakeHead = "From Kore: reports"

    static let item = try? NSRegularExpression(
        pattern: "^\u{201C}(.*)\u{201D} \\(([0-9a-f]{8})\\) (ended its turn|stopped|waiting on a card|its CLI ended)(?: · \u{201C}(.*)\u{201D})? · kore_read_chat ([0-9a-f]{8})$")

    public static func parse(_ line: String) -> (title: String, short: String, outcome: String, last: String?)? {
        guard let item, !line.contains("\n") else { return nil }
        guard let match = item.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        func group(_ i: Int) -> String? { Range(match.range(at: i), in: line).map { String(line[$0]) } }
        guard let title = group(1), let short = group(2), short == group(5), let outcome = group(3) else { return nil }
        return (title, short, outcome, group(4))
    }

    public static func lines(_ text: String) -> [String]? {
        if text.hasPrefix(wakeHead + "\n") {
            let lines = text.dropFirst(wakeHead.count + 1).split(separator: "\n").map(String.init)
            return !lines.isEmpty && lines.allSatisfy { parse($0) != nil } ? lines : nil
        }
        let lead = "From Kore: "
        guard text.hasPrefix(lead), parse(String(text.dropFirst(lead.count))) != nil else { return nil }
        return [String(text.dropFirst(lead.count))]
    }

    public static func isKore(_ text: String) -> Bool { lines(text) != nil }
}
