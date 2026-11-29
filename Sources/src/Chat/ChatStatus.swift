import KoreCore
import Observation

/// Whether the chat is working, which session it is, and what it's called: what the tab and
/// the history list show.
@MainActor @Observable
package final class ChatStatus {
    package private(set) var isRunning = false
    /// Claude session id / Codex thread id, once known.
    package private(set) var sessionId: String?
    /// The CLI's name for the conversation (AI title or rename); nil until there is one.
    /// Never empty: a blank one is no name.
    package var name: String? {
        didSet { if let name, Self.blank(name) { self.name = nil } }
    }
    /// The first thing the user said, for a title until there's a name.
    package private(set) var firstPrompt: String?
    /// Opened from a past session (history, or restored tabs).
    package let resumed: Bool
    private var heardFrom = false

    package init(resume: SessionSummary?) {
        sessionId = resume?.id
        name = resume.flatMap { Self.blank($0.title) ? nil : $0.title }
        resumed = resume != nil
    }

    /// A past session, or one where something was said: `sessionId` can be resumed.
    package var hasConversation: Bool { resumed || firstPrompt != nil || heardFrom }

    package func title(fallback: String) -> String {
        name ?? firstPrompt.flatMap(FallbackTitle.from) ?? fallback
    }

    package func apply(_ event: ChatEvent) {
        switch event {
        case .sessionIdentified(let id):
            sessionId = id
        case .titleChanged(let title, let rename):
            if rename || name == nil { name = title }
        case .titleAnnounced(let title):
            if name == nil { name = title }
        case .turnStarted:
            isRunning = true
        case .turnFinished, .exited:
            isRunning = false
        case .userMessage(let text, _, _):
            // Kore's report words never title a chat.
            if firstPrompt == nil, !text.isEmpty, !KoreReportWords.isKore(text) { firstPrompt = text }
        case .peerMessage:
            heardFrom = true
        case .replayed(let events):
            events.forEach(apply)
            isRunning = false
        default:
            break
        }
    }

    private static func blank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }

    /// Set at send, before the CLI confirms a turn; cleared when it says nothing will run.
    package func setRunning(_ on: Bool) { isRunning = on }
}

/// What a chat goes by before it has a name: its first prompt with whitespace collapsed, cut to
/// 60 characters. That's the Codex extension's own fallback title, which Kore also saves as the
/// name of a Codex thread it started, so every list shows the same one.
package enum FallbackTitle {
    package static let limit = 60

    package static func from(_ prompt: String) -> String? {
        let words = prompt.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return nil }
        let line = words.joined(separator: " ")
        guard line.count > limit else { return line }
        let cut = line.prefix(limit - 1)
        // At a word's end when there's one in the second half; mid-word otherwise.
        let end = cut.lastIndex(of: " ").flatMap { cut.distance(from: cut.startIndex, to: $0) > limit / 2 ? $0 : nil }
        return String(cut[..<(end ?? cut.endIndex)]) + "…"
    }
}
