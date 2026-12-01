import Foundation

/// A chat's work for another chat ends: that chat is told once (the owner, 2026-11-29). Chat A sends
/// chat B a message; when B's turn ends with nothing left queued, or B stops on a card, and A's
/// message was the last B took (none from the owner or another chat since), Kore sends A one line,
/// as a message from another chat goes: queued while A works, waking it when it's idle.
extension Chat {
    /// Delivers a report to the chat that sent the work (Kore's agent channel sets it): only to a
    /// chat that's open with its Arsenal on.
    @MainActor package static var arsenalReportSend: ((_ to: UUID, _ from: Chat, _ line: String) -> Void)?

    /// The line the sending chat gets.
    package static func arsenalReportLine(title: String, short: String, how: String) -> String {
        "From Kore: \u{201C}\(title)\u{201D} (\(short)) finished your message · \(how) · kore_read_chat \(short) for the answer."
    }

    /// How the work ended, after `event`: nil while it goes on (a turn queued after it, nothing
    /// that ends or waits).
    func arsenalReportHow(_ event: ChatEvent, wasRunning: Bool) -> String? {
        if Self.isReplayed(event) { return nil }
        switch event {
        case .turnFinished(_, let outcome, _):
            guard queuedCount == 0 else { return nil }
            if outcome == .interrupted { return "stopped" }
            return approvals.pending.isEmpty ? "done" : "waiting on a card"
        case .approvalRequested:
            return approvals.pending.isEmpty ? nil : "waiting on a card"
        case .exited:
            return wasRunning ? "its CLI ended" : nil
        default:
            return nil
        }
    }

    private static func isReplayed(_ event: ChatEvent) -> Bool { ChatEngine.isReplay(event) }

    /// After each event: the sender told, once, as the work it gave ends.
    func arsenalReportDone(_ event: ChatEvent, wasRunning: Bool) {
        guard let to = arsenalReportTo, let how = arsenalReportHow(event, wasRunning: wasRunning) else { return }
        arsenalReportTo = nil
        let line = Self.arsenalReportLine(title: title, short: String(id.uuidString.prefix(8)).lowercased(), how: how)
        // After this event has been taken in, not inside it.
        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            Self.arsenalReportSend?(to, self, line)
        }
    }

    /// A report from Kore: sent as another chat's message goes, but not one that earns a report
    /// itself, nor one that takes this chat's own sender's away.
    package func arsenalReport(_ line: String) {
        let kept = arsenalReportTo
        note("Arsenal · from Kore")
        _ = sendFromLink(line)
        arsenalReportTo = kept
    }
}
