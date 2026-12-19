import AgentTools
import Foundation
import KoreCore

package enum PlanAllowRails {
    package struct Stop: Equatable, Sendable {
        package var reason: String
        package var critical = false
        package var deletes: String?
    }

    package static func title(_ command: String, _ reason: String) -> String {
        "Plan asks: \(ClaudeAutoStops.oneLine(command, max: 120)) (\(reason))"
    }

    static let shellTools: Set<String> = ["Bash", "commandExecution", "commandExecution.network"]

    static func mayAllow(_ ask: Approval) -> Bool {
        ask.isPermission && ask.command != nil && shellTools.contains(ask.tool ?? "") && !ask.autoStop && ask.allowNote == nil && ask.held == nil
    }

    package static func stop(
        _ ask: Approval, cwd: String, helper: Bool,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Stop? {
        if ask.fileGuard { return Stop(reason: ask.title, deletes: ask.title) }
        let here = ask.cwd ?? cwd
        if helper, ask.tool == "fileChange" {
            let gone = ask.changes.filter { $0.kind == .delete }.map(\.path)
            if !gone.isEmpty { return Stop(reason: HelperFileGuard.line(gone), deletes: HelperFileGuard.line(gone)) }
        }
        guard let command = ask.command, shellTools.contains(ask.tool ?? "") else { return nil }
        if helper, let found = HelperFileGuard.check(command, cwd: here, exists: exists) {
            let line = HelperFileGuard.line(found)
            return Stop(reason: line, critical: KoreAlwaysRule.critical(command, cwd: here), deletes: line)
        }
        let critical = KoreAlwaysRule.critical(command, cwd: here)
        guard let reason = KoreAskList.reason(for: command, cwd: here) ?? (critical ? KoreAskList.criticalReason : nil) else { return nil }
        return Stop(reason: reason, critical: critical)
    }

    static func railed(_ command: String, cwd: String) -> Bool {
        KoreAskList.reason(for: command, cwd: cwd) != nil || KoreAlwaysRule.critical(command, cwd: cwd)
    }

    package static func card(_ ask: Approval, _ stop: Stop, cwd: String) -> Approval {
        if ask.fileGuard { return ask }
        let here = ask.cwd ?? cwd
        let rule: String? = {
            guard stop.deletes == nil, !stop.critical, ask.canAlwaysAllow, let command = ask.command else { return nil }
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
        card.fileGuard = stop.deletes != nil
        return card
    }
}
