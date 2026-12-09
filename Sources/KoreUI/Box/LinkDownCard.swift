import Foundation
import Observation

@MainActor @Observable
final class LinkDownCard {
    typealias Instant = ContinuousClock.Instant

    static let showAfter: Duration = .seconds(5)
    static let hideAfter: Duration = .seconds(5)
    static let dropWindow: Duration = .seconds(60)
    static let dropsToSay = 3

    private(set) var shown = false
    private(set) var keepsDropping = false
    private(set) var lastHeard: Date?

    @ObservationIgnored var stableAfter: Duration
    @ObservationIgnored private var down = false
    @ObservationIgnored private var downAt: Instant?
    @ObservationIgnored private var upAt: Instant?
    @ObservationIgnored private var drops: [Instant] = []

    init(stableAfter: Duration = .seconds(30)) {
        self.stableAfter = stableAfter
    }

    func linked(_ up: Bool, at now: Instant, heard: Date? = nil) {
        if let heard { lastHeard = heard }
        if up, !down, upAt == nil { upAt = now }
        guard up == down else { return tick(at: now) }
        if up {
            down = false
            upAt = now
        } else {
            down = true
            downAt = now
            if let upAt, now - upAt < stableAfter { drops.append(now) }
            upAt = nil
        }
        tick(at: now)
    }

    func tick(at now: Instant) {
        drops.removeAll { now - $0 >= Self.dropWindow }
        let dropping = drops.count >= Self.dropsToSay
        if keepsDropping != dropping { keepsDropping = dropping }
        if down {
            if !shown, let downAt, now - downAt >= Self.showAfter { shown = true }
        } else if shown, let upAt, now - upAt >= hold {
            shown = false
            lastHeard = nil
        }
    }

    private var hold: Duration { drops.isEmpty ? Self.hideAfter : max(Self.hideAfter, stableAfter) }

    var wake: Instant? {
        if down { return shown ? dropExpiry : downAt.map { $0 + Self.showAfter } }
        guard shown, let upAt else { return nil }
        let close = upAt + hold
        return dropExpiry.map { min($0, close) } ?? close
    }

    private var dropExpiry: Instant? { keepsDropping ? drops.first.map { $0 + Self.dropWindow } : nil }
}
