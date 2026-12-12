import Observation

@MainActor @Observable
package final class ApprovalsStore {
    package init() {}

    package private(set) var pending: [Approval] = []
    package var offerImplementPlan = false

    package func apply(_ event: ChatEvent) {
        switch event {
        case .approvalRequested(let approval):
            pending.append(approval)
        case .approvalWithdrawn(let id):
            remove(id)
        case .planReady:
            offerImplementPlan = true
        case .turnStarted:
            offerImplementPlan = false
        case .turnFinished:
            pending.removeAll { $0.held == nil && !$0.autoStop && $0.agent == .main }
        case .exited:
            pending.removeAll()
            offerImplementPlan = false
        case .replayed(let events):
            events.forEach(apply)
            offerImplementPlan = false
            pending.removeAll()
        default:
            break
        }
    }

    package func remove(_ id: String) {
        pending.removeAll { $0.id == id }
    }
}
