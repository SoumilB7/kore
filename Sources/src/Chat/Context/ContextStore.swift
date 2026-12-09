import Foundation
import Observation

/// How full the chat's context is, and whether it's being compacted: what the composer's wheel
/// shows. Usage comes from the CLI (main agent only); "compacting" runs from the CLI's start
/// (or Kore's click) to its compaction or failure.
@MainActor @Observable
package final class ContextStore {
    package init() {}

    package private(set) var usage: ContextUsage?
    package private(set) var compacting = false
    /// Kore compacts by itself when a turn ends at or past this percent of the window (one of
    /// `snapPoints`); nil: off, and the chat compacts at the CLI's own point, the ring's end
    /// (`CompactionPin`: the CLI's own auto-compact is Kore's backstop, not its decision).
    package var autoCompactAt: Int?

    /// Where the auto-compact point can go; past the last is off.
    package nonisolated static let snapPoints = [50, 60, 70, 80, 90]

    package func apply(_ event: ChatEvent) {
        switch event {
        case .contextUsage(let next):
            // A history's reading says how much is in use but not the window (a replay's
            // translator hasn't heard the CLI): the window already known stays, so a rollback's
            // history, applied after the relaunched CLI's own reading, never empties the wheel.
            if next.window == nil, let known = usage, known.window != nil {
                var kept = ContextUsage(used: next.used, window: known.window, autoCompacts: next.autoCompacts ?? known.autoCompacts, at: next.at)
                kept.approximate = next.approximate
                usage = kept
            } else {
                usage = next
            }
        case .compactionStarted:
            compacting = true
        case .compacted, .compactionFailed, .compactionStopped, .exited:
            compacting = false
        case .replayed(let events):
            events.forEach(apply)
            // A past compaction that never finished isn't still running.
            compacting = false
        default:
            break
        }
    }

    /// A fork's reading before its own: its original's, so its wheel opens filled as the original's
    /// is, against the same window. Marked as Kore's estimate; the reading its history replays (as
    /// at the message it was forked from) and then its CLI's own replace it, the window kept until
    /// its CLI says one. `filled` false: nothing came before its first message, so only the window.
    /// Not an event, so it never starts an auto-compact.
    package func seedFork(_ original: ContextUsage, filled: Bool) {
        if let usage {
            // Its history's reading came first: the original's window under it.
            guard usage.window == nil, original.window != nil else { return }
            var kept = ContextUsage(used: usage.used, window: original.window, autoCompacts: usage.autoCompacts ?? original.autoCompacts, at: usage.at)
            kept.approximate = usage.approximate
            self.usage = kept
        } else if filled {
            var seed = ContextUsage(used: original.used, window: original.window, autoCompacts: original.autoCompacts, at: original.at)
            seed.approximate = true
            usage = seed
        }
    }

    /// Kore asked for a compaction; the CLI's own start may follow.
    package func begin() { compacting = true }

    /// The compaction Kore asked for never reached the CLI (it didn't start).
    package func end() { compacting = false }

    /// Used / window, 0…1; nil until the CLI has said its window.
    package var fraction: Double? {
        guard let usage, let window = usage.window, window > 0 else { return nil }
        return min(max(Double(usage.used) / Double(window), 0), 1)
    }

    /// The point as a fraction of the window, for the ring and the track.
    package var threshold: Double? { autoCompactAt.map { Double($0) / 100 } }

    /// Usage has reached the point (the ring's end when the dial is off): the turn ending now compacts.
    package var pastPoint: Bool {
        guard let fraction else { return false }
        return fraction >= (threshold ?? 1)
    }

    /// The tokens in use, "~58k" while they're Kore's estimate.
    package var usedText: String {
        guard let usage else { return "" }
        return (usage.approximate ? "~" : "") + Self.tokens(usage.used)
    }

    /// 1.2k, 18k, 403k, 1.1M, 12M (T3 Code's format): at most three figures, the one token count
    /// every view shows (the context wheel, the agent rows and the map).
    package static func tokens(_ count: Int) -> String {
        let k = (Double(count) / 1_000 * 10).rounded() / 10
        let m = (Double(count) / 1_000_000 * 10).rounded() / 10
        switch count {
        case ..<1_000: return "\(count)"
        case _ where k < 10: return trimmed(k) + "k"
        case _ where k.rounded() < 1_000: return "\(Int(k.rounded()))k"
        case _ where m < 10: return trimmed(m) + "M"
        default: return "\(Int(m.rounded()))M"
        }
    }

    /// One decimal, without a trailing ".0".
    private static func trimmed(_ value: Double) -> String {
        let text = String(format: "%.1f", value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    /// "62%", or "<1%" for a sliver.
    package static func percent(_ fraction: Double) -> String {
        let value = fraction * 100
        if value > 0 && value < 1 { return "<1%" }
        return "\(Int(value.rounded()))%"
    }
}
