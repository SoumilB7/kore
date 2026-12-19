import Foundation
import KoreCore

package struct ArsenalCloseHold: Equatable, Sendable {
    package var turn = false
    package var network = false
    var held = false
    package var card = false
    package var draft = false
    package var attachments = false
    package var agents = false
    package var commands = false
    package var boxAway = false
    package var lastTab = false

    package init() {}

    package static let turnLine = "It's working: stop it (kore stop) or let it finish first."

    package var refusal: String? {
        if turn { return Self.turnLine }
        if network { return "A message in it waits for the network." }
        if held { return "A message in it waits to be sent." }
        if card { return "A card in it waits for an answer." }
        if draft { return "Its composer has text not sent." }
        if attachments { return "Its composer has files not sent." }
        if agents { return "Its sub-agents are running." }
        if commands { return "Commands it started still run (kore show lists them)." }
        if boxAway { return "Its box can't be reached now: closing would leave it open there." }
        if lastTab { return "It's its window's last tab, in a window this chat didn't open all of: only you close that window." }
        return nil
    }
}

extension Chat {
    package var arsenalCloseHold: ArsenalCloseHold {
        var hold = ArsenalCloseHold()
        hold.turn = isBusy || queuedCount > 0
        hold.network = isWaitingForNetwork
        hold.held = heldCount > 0
        hold.card = !approvals.pending.isEmpty
        hold.draft = command != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        hold.attachments = !attachments.isEmpty
        hold.agents = !transcriptView.runningAgents.isEmpty
        hold.commands = commands.summary.total > 0
        return hold
    }

}
