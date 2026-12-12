import KoreCore
import Observation

@MainActor @Observable
package final class ChatStatus {
    package private(set) var isRunning = false
    package private(set) var sessionId: String?
    package var name: String? {
        didSet { if let name, Self.blank(name) { self.name = nil } }
    }
    package private(set) var firstPrompt: String?
    package let resumed: Bool
    private var heardFrom = false

    package init(resume: SessionSummary?) {
        sessionId = resume?.id
        name = resume.flatMap { Self.blank($0.title) ? nil : $0.title }
        resumed = resume != nil
    }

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

    package func setRunning(_ on: Bool) { isRunning = on }
}

enum FallbackTitle {
    package static let limit = 60

    package static func from(_ prompt: String) -> String? {
        let words = prompt.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return nil }
        let line = words.joined(separator: " ")
        guard line.count > limit else { return line }
        let cut = line.prefix(limit - 1)
        let end = cut.lastIndex(of: " ").flatMap { cut.distance(from: cut.startIndex, to: $0) > limit / 2 ? $0 : nil }
        return String(cut[..<(end ?? cut.endIndex)]) + "…"
    }
}
