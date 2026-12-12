import src
@MainActor
package enum AgentTaps {
    package static var on = false
    package static var event: ((Chat, ChatEvent) -> Void)?
    package static var closed: ((Chat) -> Void)?
    package static var setAllowed: ((Bool) -> Void)?
    package static var setTier: ((_ chat: String, ArsenalTier?) -> Void)?
    package static var stopAll: (() -> Void)?
}

extension Chat {
    package var agentContext: (used: Int, window: Int?)? { context.usage.map { ($0.used, $0.window) } }
}
