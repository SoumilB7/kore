import Foundation

/// A helper's ground rule (the owner via Kore-main, 2026-12-03, after the ambiguity runs: helpers
/// guessed, and deleted a backup unasked, until one line told them to ask). Kore puts it in front
/// of each Arsenal message to a chat its sender opened: a new chat's first message, and each send,
/// ask or fork's message to a chat that chat opened. Never in the owner's own messages, nor in a
/// message to a chat its sender didn't open; `rules: false` leaves it out. The CLI reads it; the
/// view leaves it out (`MessageSender.shownText`), as it does a "From …:" lead; copy and fork keep it.
package enum HelperRule {
    package static let line = "If anything is unclear, or something can't be undone (deleting, overwriting), ask before doing it."

    /// `text` with the rule in front. Never a "/" command or a "!" line (each the CLI's, or
    /// refused, as it is), an empty message, or one that has it already.
    package static func applied(_ text: String) -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !body.hasPrefix(line) else { return text }
        if let lead = Chat.arsenalLead(body), lead == "/" || lead == "!" { return text }
        return line + "\n\n" + body
    }

    /// What the view shows of a message: the rule left out.
    package static func shown(_ text: String) -> String {
        guard text.hasPrefix(line) else { return text }
        let rest = text.dropFirst(line.count).drop { $0.isWhitespace || $0.isNewline }
        return rest.isEmpty ? text : String(rest)
    }
}
