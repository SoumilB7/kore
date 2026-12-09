import Foundation

/// How often a followed chat's stream goes to a client (0.3.14, §7b; the owner's "dynamic, network
/// dependent", fluidity first): at full rate on a quick link, a few frames a second on a slow or
/// flaky one, fewer once the box's queue to it backs up. The Mac measures the round trip (its
/// checks' answers) and says it (`link.pace`) with whether the link dropped lately; the box adds
/// what it sees of its own queue to the client. The first frame always goes at once.
package enum LinkPace: Int, Comparable, Sendable {
    /// The box's queue to the client backs up.
    case backed
    /// A slow or flaky link, or one not measured yet.
    case slow
    /// A quick link, no queue building.
    case quick

    /// Frames a second while a chat streams.
    package var perSecond: Double {
        switch self {
        case .quick: 30
        case .slow: 4
        case .backed: 2
        }
    }

    package static func < (a: LinkPace, b: LinkPace) -> Bool { a.rawValue < b.rawValue }

    /// In a welcome's caps: this box takes `link.pace`.
    package static let cap = "pace"
    package static let type = "link.pace"
    /// A round trip under this is a quick link.
    package static let quickBelow: Duration = .milliseconds(80)
    /// Bytes queued to the client: from `buildingAt` it isn't quick; from `backedAt`, backed.
    package static let buildingAt = 32 * 1024
    package static let backedAt = 256 * 1024

    /// The pace for a link: its round trip (nil: not measured), whether it dropped lately, and the
    /// bytes queued to it.
    package static func of(roundTrip: Duration?, flaky: Bool, backlog: Int) -> LinkPace {
        if backlog >= backedAt { return .backed }
        guard backlog < buildingAt, !flaky, let roundTrip, roundTrip < quickBelow else { return .slow }
        return .quick
    }

    /// The Mac's word: its round trip in milliseconds, and whether the link dropped lately.
    package static func message(roundTrip: Duration, flaky: Bool) -> Data {
        let ms = Int((Double(roundTrip.components.seconds) * 1000 + Double(roundTrip.components.attoseconds) / 1e15).rounded())
        return Data(#"{"t":"link.pace","rtt":\#(ms),"flaky":\#(flaky)}"#.utf8)
    }

    /// A `link.pace` as the box reads it.
    package static func read(_ data: Data) -> (roundTrip: Duration, flaky: Bool)? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["t"] as? String == type,
            let ms = object["rtt"] as? Int, ms >= 0
        else { return nil }
        return (.milliseconds(ms), object["flaky"] as? Bool ?? false)
    }
}
