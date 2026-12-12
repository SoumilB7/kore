import src

extension AgentKind {
    package var hoverLine: String {
        switch self {
        case .fork: "Fork · knows this chat"
        case .fresh: "Fresh · starts from its brief"
        }
    }
}
