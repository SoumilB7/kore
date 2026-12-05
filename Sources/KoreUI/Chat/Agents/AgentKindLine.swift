import src

extension AgentKind {
    /// A sub-agent's hover line: how it started, in one line.
    package var hoverLine: String {
        switch self {
        case .fork: "Fork · knows this chat"
        case .fresh: "Fresh · starts from its brief"
        }
    }
}
