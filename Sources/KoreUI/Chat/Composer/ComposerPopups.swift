import Foundation
import src

enum OpenPopup: Equatable {
    case slash, usage, usageCard, account, importer, contextCard, agentMap, menu, model, mode
}

extension Chat {
    var hasPopup: Bool {
        usage.isOpen || usage.extended || account.isOpen || importer.isOpen || contextCard.shown || agentMap.isOpen
            || picker.open != nil
    }

    func closePopups(keeping kept: OpenPopup? = nil) {
        if kept != .slash, !slashClosed { slashClosed = true }
        if kept != .usage { usage.close() }
        if kept != .usageCard, usage.extended { usage.closeExtended() }
        if kept != .account { account.close() }
        if kept != .importer, importer.isOpen { importer.close() }
        if kept != .contextCard { contextCard.close() }
        if kept != .agentMap, agentMap.isOpen { agentMap.close() }
        if let open = picker.open, kept != open.popup { picker.close() }
    }

    func ownPopups() {
        contextCard.opening = { [weak self] in self?.closePopups(keeping: .contextCard) }
        agentMap.opening = { [weak self] in self?.closePopups(keeping: .agentMap) }
    }
}
