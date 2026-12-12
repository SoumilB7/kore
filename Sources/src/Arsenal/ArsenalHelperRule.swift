import Foundation

package enum HelperRule {
    package static let line = "If anything is unclear, or something can't be undone (deleting, overwriting), ask before doing it."

    package static func applied(_ text: String) -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !body.hasPrefix(line) else { return text }
        if let lead = Chat.arsenalLead(body), lead == "/" || lead == "!" { return text }
        return line + "\n\n" + body
    }

    package static func shown(_ text: String) -> String {
        guard text.hasPrefix(line) else { return text }
        let rest = text.dropFirst(line.count).drop { $0.isWhitespace || $0.isNewline }
        return rest.isEmpty ? text : String(rest)
    }
}
