import Foundation

package protocol Step {
    var label: String { get }
    var timeout: Duration? { get }
    @MainActor func run(_ story: StoryContext) async throws
}

extension Step {
    package var timeout: Duration? { nil }
}

struct StorySkip: Error, CustomStringConvertible {
    package let reason: String
    package init(_ reason: String) { self.reason = reason }
    package var description: String { "SKIP: " + reason }
}

enum StoryFailure: Error, CustomStringConvertible {
    case timedOut(String)
    case expectation(String)
    case elementNotFound(String, nearby: [String])
    case modelMissing(String)
    case needsRealInput(String)
    case other(String)

    package var description: String {
        switch self {
        case .timedOut(let what): "timed out waiting for \(what)"
        case .expectation(let what): "expected \(what)"
        case .elementNotFound(let id, let nearby):
            "element not found: \(id)" + (nearby.isEmpty ? "" : " (registered nearby: \(nearby.joined(separator: ", ")))")
        case .modelMissing(let what): "not in the model: \(what)"
        case .needsRealInput(let what): "\(what) needs --real-input"
        case .other(let what): what
        }
    }
}
