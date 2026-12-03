import AgentTools
import Foundation
import KoreCore

/// "Allow commands in Plan" on Auto's rails (the owner via Kore-main, 2026-12-03): planning with
/// the switch on, Kore allows a permission itself, but never one Auto would stop. Those raise the
/// card Auto shows (Run once, Always allow its kind, Dismiss; a critical removal only the person's,
/// in Manual mode); everything else still runs without asking. Plan's own cards (Ready to code?,
/// questions) are never a permission, so never this.
///
/// Auto's rails, for a shell command (Claude's Bash, Codex's command):
/// - Kore's reading of the line (`KoreAskList.reason`): a download piped into a shell, a critical
///   removal, a removal of paths Kore can't see;
/// - the critical floor (`KoreAlwaysRule.critical`): no Always allow, no Run once;
/// - a helper's deletes and replaces (`KoreDeleteGuard`, `ArsenalHelpers`): only the owner, once.
///   Claude's hook already asks those (its card is the guard's); a Codex helper's command or patch
///   that deletes is read here.
package enum PlanAllowRails {
    /// Why Kore doesn't allow it itself.
    package struct Stop: Equatable, Sendable {
        package var reason: String
        /// `KoreAlwaysRule.critical`: only the person, in Manual mode.
        package var critical = false
        /// The guard's line (`Deletes old/`): a helper's deletion, the owner's alone.
        package var deletes: String?
    }

    /// The card's lead.
    package static func title(_ command: String, _ reason: String) -> String {
        "Plan asks: \(ClaudeAutoStops.oneLine(command, max: 120)) (\(reason))"
    }

    /// The shell tools a card's command is one of.
    static let shellTools: Set<String> = ["Bash", "commandExecution", "commandExecution.network"]

    /// Why planning with the switch on doesn't answer `ask` itself; nil: it runs. `cwd`: the
    /// chat's folder, where the card names none; `helper`: the chat is one (`ArsenalHelpers`).
    package static func stop(
        _ ask: Approval, cwd: String, helper: Bool,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Stop? {
        // The guard's own card (Claude's hook asked): the owner's.
        if ask.deleteGuard { return Stop(reason: ask.title, deletes: ask.title) }
        let here = ask.cwd ?? cwd
        if helper, ask.tool == "fileChange" {
            let gone = ask.changes.filter { $0.kind == .delete }.map(\.path)
            if !gone.isEmpty { return Stop(reason: KoreDeleteGuard.line(gone), deletes: KoreDeleteGuard.line(gone)) }
        }
        guard let command = ask.command, shellTools.contains(ask.tool ?? "") else { return nil }
        if helper, let found = KoreDeleteGuard.check(command, cwd: here, exists: exists) {
            let line = KoreDeleteGuard.line(found)
            return Stop(reason: line, critical: KoreAlwaysRule.critical(command, cwd: here), deletes: line)
        }
        let critical = KoreAlwaysRule.critical(command, cwd: here)
        guard let reason = KoreAskList.reason(for: command, cwd: here) ?? (critical ? KoreAskList.criticalReason : nil) else { return nil }
        return Stop(reason: reason, critical: critical)
    }

    /// A shell line Auto's rails stop (without the helper's guard): Claude's Always allow on its
    /// card keeps the kind (`KoreAlwaysRule`), as Auto's does.
    package static func railed(_ command: String, cwd: String) -> Bool {
        KoreAskList.reason(for: command, cwd: cwd) != nil || KoreAlwaysRule.critical(command, cwd: cwd)
    }

    /// The card for a stopped ask: Auto's. Run once (the ask, allowed this once), Always allow
    /// the kind where Auto offers it (never a critical removal or a helper's deletion), Dismiss;
    /// a critical removal says it's only the person's, in Manual mode.
    package static func card(_ ask: Approval, _ stop: Stop, cwd: String) -> Approval {
        if ask.deleteGuard { return ask }
        let here = ask.cwd ?? cwd
        let rule: String? = {
            guard stop.deletes == nil, !stop.critical, ask.canAlwaysAllow, let command = ask.command else { return nil }
            // Codex keeps its own proposed prefix; Claude, the kind Kore reads.
            return ask.tool == "Bash" ? KoreAlwaysRule.rule(for: command, cwd: here) : (ask.alwaysRule ?? KoreAlwaysRule.rule(for: command, cwd: here))
        }()
        var card = Approval(
            id: ask.id, title: stop.deletes ?? title(ask.command ?? ask.title, stop.reason), detail: ask.detail, body: ask.body,
            canAlwaysAllow: rule != nil, questions: [], changes: ask.changes, agent: ask.agent)
        card.autoStop = true
        card.tool = ask.tool
        card.command = ask.command
        card.cwd = here
        card.alwaysRule = rule
        card.allowNote = stop.critical ? ClaudeAutoStops.criticalLine : nil
        card.deleteGuard = stop.deletes != nil
        return card
    }
}
