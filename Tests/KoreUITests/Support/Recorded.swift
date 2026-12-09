import Foundation

@testable import KoreUI
@testable import src

@MainActor
enum Recorded {
    nonisolated static let claude = ["claude-tool", "claude-stop", "claude-plan", "claude-compact", "claude-queued-inturn", "claude-queued-nextturn"]
    nonisolated static let codex = ["codex-tool", "codex-steer", "codex-stop"]

    static func events(_ name: String) throws -> [ChatEvent] {
        name.hasPrefix("codex") ? try Drive.codex(name) : try Drive.claude(name)
    }

    static func all() throws -> [ChatEvent] {
        try (claude + codex).flatMap(events)
    }
}

struct Seeded: RandomNumberGenerator {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
