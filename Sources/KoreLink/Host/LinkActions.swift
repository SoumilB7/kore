import Foundation
import KoreUI
import LinkProtocol
import src

@MainActor
enum LinkActions {
    struct Outcome {
        var ok: Bool
        var code: ResultCode?
        var message: String?
        var newChat: Chat?
        var newWindowId: String?
        var newTabId: String?

        static let done = Outcome(ok: true)
        static func failed(_ code: ResultCode, _ message: String) -> Outcome { Outcome(ok: false, code: code, message: message) }
    }

    static func apply(_ command: LinkCommand, chat: Chat?, files: [URL] = [], control: LinkControlLevel = .standard, fullAccess: Bool = false) -> Outcome {
        if let held = chat?.heldLine {
            if case .stop = command {} else { return .failed(.elsewhere, held) }
        }
        if case .deny(let code, let message) = LinkPolicy.check(command, chat.map(LinkSnapshot.facts), control: control, fullAccess: fullAccess) {
            return .failed(code, message)
        }
        switch command {
        case .send(_, let text, _):
            guard let chat else { return .failed(.goneChat, "") }
            return chat.sendFromLink(text, files: files) ? .done : .failed(.busy, "The chat can't take a message right now.")
        case .stop:
            chat?.stop()
            return .done
        case .answer(_, let cardId, let action, _, let answers):
            guard let chat else { return .failed(.goneChat, "") }
            if cardId == chat.approvals.planReadyCard { return planReady(chat, action == .implement ? .implement : .stay) }
            guard let approval = chat.approvals.pending.first(where: { $0.id == cardId }) else {
                return .failed(.goneCard, "That was answered or withdrawn.")
            }
            let decision: Decision
            switch action {
            case .allow: decision = .allow
            case .deny: decision = .deny
            case .approvePlan: decision = .approvePlan(autoAcceptEdits: false)
            case .approvePlanAcceptEdits: decision = .approvePlan(autoAcceptEdits: true)
            case .keepPlanning: decision = .keepPlanning
            case .submitAnswers: decision = .answers(answers ?? [:])
            default: return .failed(.action, "That card doesn't take that answer.")
            }
            chat.answer(approval, decision)
            return .done
        case .setMode(_, let modeId):
            chat?.setMode(modeId, remember: false)
            return .done
        case .setPlan(_, let on):
            chat?.setPlanMode(on)
            return .done
        case .planReady(_, let choice):
            guard let chat else { return .failed(.goneChat, "") }
            return planReady(chat, choice)
        case .new(let windowId, let provider):
            guard let workspace = LinkSnapshot.workspaces().first(where: { LinkSnapshot.windowID($0) == windowId }) else {
                return .failed(.goneWindow, "That window isn't open in Kore any more.")
            }
            guard let chat = workspace.startChatFromLink(provider: provider) else { return .failed(.invalid, "No such CLI.") }
            return Outcome(ok: true, newChat: chat, newWindowId: windowId)
        case .control:
            return .failed(.invalid, "Kore doesn't know that command.")
        case .unknown:
            return .failed(.invalid, "Kore doesn't know that command.")
        }
    }

    private static func planReady(_ chat: Chat, _ choice: LinkCommand.PlanChoice) -> Outcome {
        guard chat.approvals.offerImplementPlan else { return .failed(.goneCard, "No plan is waiting.") }
        switch choice {
        case .implement:
            chat.setPlanMode(false)
            chat.approvals.offerImplementPlan = false
            return chat.sendFromLink("Implement the plan.") ? .done : .failed(.busy, "The chat can't take a message right now.")
        case .stay, .unknown:
            chat.stayInPlanMode()
            return .done
        }
    }
}
