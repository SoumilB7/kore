import Foundation
import KoreTrust
import Observation

@MainActor @Observable
package final class KeyChanges {
    package static let shared = KeyChanges()

    package private(set) var heard: [RekeyWire.Changed] = []
    @ObservationIgnored package var changed: (() -> Void)?

    package init() {}

    package func heard(_ change: RekeyWire.Changed) {
        guard !heard.contains(where: { $0.device == change.device && abs($0.at.timeIntervalSince(change.at)) < 60 }) else { return }
        heard = Array((heard + [change]).suffix(10))
        changed?()
    }

    package func lines(now: Date = Date(), within: TimeInterval = 86400, zone: TimeZone = .current) -> [String] {
        heard.filter { now.timeIntervalSince($0.at) <= within }.reversed().map { $0.line(zone: zone) }
    }
}
