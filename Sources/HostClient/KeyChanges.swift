import Foundation
import KoreTrust
import Observation

/// Key changes the boxes told this Mac of (RC1, R1-N1): a Mac's key moved by a handover or the
/// owner's console. Devices shows each, the last day's, in the one plain line every owner device
/// shows: "MacBook's key changed at 14:05. If this wasn't you, remove it."
@MainActor @Observable
package final class KeyChanges {
    package static let shared = KeyChanges()

    package private(set) var heard: [RekeyWire.Changed] = []
    /// Devices redraws (set by it).
    @ObservationIgnored package var changed: (() -> Void)?

    package init() {}

    /// One box's word of a change; the same change from several boxes is one line.
    package func heard(_ change: RekeyWire.Changed) {
        guard !heard.contains(where: { $0.device == change.device && abs($0.at.timeIntervalSince(change.at)) < 60 }) else { return }
        heard = Array((heard + [change]).suffix(10))
        changed?()
    }

    /// The last `within` seconds' lines, newest first.
    package func lines(now: Date = Date(), within: TimeInterval = 86400, zone: TimeZone = .current) -> [String] {
        heard.filter { now.timeIntervalSince($0.at) <= within }.reversed().map { $0.line(zone: zone) }
    }
}
