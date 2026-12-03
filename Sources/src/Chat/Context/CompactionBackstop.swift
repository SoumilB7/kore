import Foundation
import KoreCore

/// Claude's own auto-compact is off at every launch (`CompactionPin`). Kore counts: when a turn's
/// real usage reaches the CLI's point (the wheel's window) while the turn runs, the CLI's
/// auto-compact goes on, so it compacts at its next step; it goes off again once a compaction
/// ends or the turn does. A CLI that exits forgets it: its next launch is off, and nothing is
/// sent to the one that's gone. Between turns the chat compacts by itself (`Chat`).
package struct CompactionBackstop: Equatable {
    package enum Switch: Equatable { case on, off }

    /// What Kore last told this process; false for a fresh launch.
    package private(set) var cliOn = false
    private var inTurn = false

    package init() {}

    /// A new process, launched with it off.
    package mutating func launched() {
        cliOn = false
        inTurn = false
    }

    /// What to tell the CLI for `event`, if anything.
    package mutating func take(_ event: ChatEvent) -> Switch? {
        switch event {
        case .turnStarted:
            inTurn = true
        case .contextUsage(let usage):
            guard inTurn, !cliOn, !usage.approximate, let window = usage.window, window > 0, usage.used >= window else { return nil }
            cliOn = true
            return .on
        case .compacted, .compactionFailed, .compactionStopped:
            return off()
        case .turnFinished:
            inTurn = false
            return off()
        case .exited:
            launched()
        default:
            break
        }
        return nil
    }

    private mutating func off() -> Switch? {
        guard cliOn else { return nil }
        cliOn = false
        return .off
    }
}

/// A turn that ended because the context was full: the CLI's own rescue is off (`CompactionPin`),
/// so Kore compacts and continues it, once, with one plain line in place of the CLI's error.
package enum ContextOverflow {
    /// What the chat says as it compacts and goes on.
    package static let line = "The context filled up mid-turn · compacting and continuing"
    /// What it says when the turn after that fills it again.
    package static let stillFull = "The context is still full after compacting · send again to go on"

    /// Claude's "Prompt is too long" (and the API's other wordings of it), Codex's
    /// `contextWindowExceeded` line.
    package static func matches(_ said: String) -> Bool {
        let text = said.lowercased()
        return wordings.contains { text.contains($0) }
    }

    private static let wordings = [
        "prompt is too long", "input is too long for requested model", "exceed context limit",
        "ran out of room in the model's context window", "context_length_exceeded", "contextwindowexceeded",
    ]
}
