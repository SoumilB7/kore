import Foundation
import Observation

@MainActor @Observable
package final class ContextStore {
    package init() {}

    package private(set) var usage: ContextUsage?
    package private(set) var compacting = false
    package var autoCompactAt: Int?

    package nonisolated static let snapPoints = [50, 60, 70, 80, 90]

    package func apply(_ event: ChatEvent) {
        switch event {
        case .contextUsage(let next):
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
            compacting = false
        default:
            break
        }
    }

    package func seedFork(_ original: ContextUsage, filled: Bool) {
        if let usage {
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

    package func begin() { compacting = true }

    package func end() { compacting = false }

    package var fraction: Double? {
        guard let usage, let window = usage.window, window > 0 else { return nil }
        return min(max(Double(usage.used) / Double(window), 0), 1)
    }

    package var threshold: Double? { autoCompactAt.map { Double($0) / 100 } }

    package var pastPoint: Bool {
        guard let fraction else { return false }
        return fraction >= (threshold ?? 1)
    }

    package var usedText: String {
        guard let usage else { return "" }
        return (usage.approximate ? "~" : "") + Self.tokens(usage.used)
    }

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

    private static func trimmed(_ value: Double) -> String {
        let text = String(format: "%.1f", value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    package static func percent(_ fraction: Double) -> String {
        let value = fraction * 100
        if value > 0 && value < 1 { return "<1%" }
        return "\(Int(value.rounded()))%"
    }
}
