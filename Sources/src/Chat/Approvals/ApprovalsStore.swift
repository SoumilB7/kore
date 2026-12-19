import Observation

@MainActor @Observable
package final class ApprovalsStore {
    package init() {}

    package private(set) var pending: [Approval] = []
    package var offerImplementPlan = false
    private var plansReady = 0

    package var planReadyCard: String { "planReady-\(plansReady)" }

    package func apply(_ event: ChatEvent) {
        switch event {
        case .approvalRequested(let approval):
            pending.append(approval)
        case .approvalWithdrawn(let id):
            remove(id)
        case .planReady:
            offerImplementPlan = true
            plansReady += 1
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

    package var ask: CardAsk? { pending.first?.ask ?? (offerImplementPlan ? .planReady : nil) }

    package func ask(agent id: String) -> CardAsk? { pending.first { $0.agent == .sub(id) }?.ask }
}

package enum CardAsk: Sendable {
    case permission, question, plan, planReady, signIn
}

extension Approval {
    package var ask: CardAsk {
        if signIn { return .signIn }
        if plan != nil { return .plan }
        if !questions.isEmpty { return .question }
        return .permission
    }
}
