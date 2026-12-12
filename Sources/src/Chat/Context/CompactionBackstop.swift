import Foundation
import KoreCore

package struct CompactionBackstop: Equatable {
    package enum Switch: Equatable { case on, off }

    private(set) var cliOn = false
    private var inTurn = false

    package init() {}

    package mutating func launched() {
        cliOn = false
        inTurn = false
    }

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

enum ContextOverflow {
    package static let line = "The context filled up mid-turn · compacting and continuing"
    static let stillFull = "The context is still full after compacting · send again to go on"

    package static func matches(_ said: String) -> Bool {
        let text = said.lowercased()
        return wordings.contains { text.contains($0) }
    }

    private static let wordings = [
        "prompt is too long", "input is too long for requested model", "exceed context limit",
        "ran out of room in the model's context window", "context_length_exceeded", "contextwindowexceeded",
    ]
}
