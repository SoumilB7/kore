import Foundation

package enum LinkPace: Int, Comparable, Sendable {
    case backed
    case slow
    case quick

    package var perSecond: Double {
        switch self {
        case .quick: 30
        case .slow: 4
        case .backed: 2
        }
    }

    package static func < (a: LinkPace, b: LinkPace) -> Bool { a.rawValue < b.rawValue }

    package static let cap = "pace"
    package static let type = "link.pace"
    package static let quickBelow: Duration = .milliseconds(80)
    package static let buildingAt = 32 * 1024
    package static let backedAt = 256 * 1024

    package static func of(roundTrip: Duration?, flaky: Bool, backlog: Int) -> LinkPace {
        if backlog >= backedAt { return .backed }
        guard backlog < buildingAt, !flaky, let roundTrip, roundTrip < quickBelow else { return .slow }
        return .quick
    }

    package static func message(roundTrip: Duration, flaky: Bool) -> Data {
        let ms = Int((Double(roundTrip.components.seconds) * 1000 + Double(roundTrip.components.attoseconds) / 1e15).rounded())
        return Data(#"{"t":"link.pace","rtt":\#(ms),"flaky":\#(flaky)}"#.utf8)
    }

    package static func read(_ data: Data) -> (roundTrip: Duration, flaky: Bool)? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["t"] as? String == type,
            let ms = object["rtt"] as? Int, ms >= 0
        else { return nil }
        return (.milliseconds(ms), object["flaky"] as? Bool ?? false)
    }
}
