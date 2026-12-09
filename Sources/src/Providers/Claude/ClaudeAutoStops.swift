import AgentTools
import Foundation
import KoreCore

@MainActor
package final class ClaudeAutoStops {
    nonisolated package static let idPrefix = "autostop-"
    nonisolated static let classifierDenial = "Permission for this action was denied by the Claude Code auto mode classifier"
    nonisolated static let safetyDenial = "Permission for this command was denied by a built-in Claude Code safety check"
    nonisolated static let otherDenial = "Permission for this action has been denied. Reason: "
    nonisolated package static let criticalLine = "Only you, in Manual mode."
    nonisolated static let passLife: TimeInterval = 600

    nonisolated package static func title(_ command: String) -> String { "Claude stopped: it needs `\(oneLine(command, max: 120))`" }
    nonisolated package static func continueMessage(_ command: String) -> String { "You may run `\(command)` once now; continue." }

    nonisolated static func isRefusal(_ text: String) -> Bool {
        text.hasPrefix(classifierDenial) || text.hasPrefix(safetyDenial) || text.hasPrefix(otherDenial)
    }

    package struct Card: Equatable, Sendable {
        package let id: String
        package let command: String
        package let cwd: String
        package let critical: Bool
        package let rule: String?
        package var title: String { ClaudeAutoStops.title(command) }

        package init(id: String, command: String, cwd: String, critical: Bool, rule: String?) {
            self.id = id
            self.command = command
            self.cwd = cwd
            self.critical = critical
            self.rule = rule
        }

        package var approval: Approval {
            var approval = Approval(
                id: id, title: title, detail: critical ? ClaudeAutoStops.criticalLine : nil, body: nil, canAlwaysAllow: !critical && rule != nil,
                questions: [])
            approval.autoStop = true
            approval.tool = "Bash"
            approval.command = command
            approval.cwd = cwd
            approval.alwaysRule = critical ? nil : rule
            approval.allowNote = critical ? ClaudeAutoStops.criticalLine : nil
            approval.retryMessage = critical ? nil : ClaudeAutoStops.continueMessage(command)
            return approval
        }
    }

    package var now: () -> Date = Date.init

    private var calls: [String: (tool: String, input: JSONValue)] = [:]
    private var last: String?
    package private(set) var refused: [String] = []
    package private(set) var card: Card?
    private var pass: KoreAskList.Pass?

    package init() {}

    package func called(_ id: String, tool: String, input: JSONValue) {
        if calls.count > 256 { calls.removeAll() }
        calls[id] = (tool, input)
        last = id
    }

    package func denied(_ id: String) {
        if !refused.contains(id) { refused.append(id) }
    }

    package func result(_ id: String, isError: Bool, text: String) {
        if isError, Self.isRefusal(text) { denied(id) }
    }

    package func turnEnded(cwd: String, auto: Bool = true) -> Card? {
        defer {
            calls.removeAll()
            last = nil
            refused.removeAll()
        }
        guard auto, let id = last, refused.contains(id), let call = calls[id], call.tool == "Bash", let command = call.input["command"]?.string else { return nil }
        let critical = KoreAlwaysRule.critical(command, cwd: cwd)
        let card = Card(
            id: Self.idPrefix + id, command: command, cwd: cwd, critical: critical, rule: critical ? nil : KoreAlwaysRule.rule(for: command, cwd: cwd))
        self.card = card
        return card
    }

    package func dismiss() -> String? {
        defer { card = nil }
        return card?.id
    }

    func runOnce(_ id: String) -> KoreAskList.Pass? {
        guard let card, card.id == id, !card.critical else { return nil }
        self.card = nil
        pass = KoreAskList.Pass(command: card.command, cwd: card.cwd, until: now().addingTimeInterval(Self.passLife))
        return pass
    }

    var openPass: KoreAskList.Pass? {
        if let pass, now().timeIntervalSince1970 >= pass.until { self.pass = nil }
        return pass
    }

    package func spend(_ r: PermissionRequest) -> Bool {
        guard let pass = openPass, r.toolName == "Bash", r.decisionReasonType == "hook", r.decisionReason == KoreAskList.passReason,
            let command = r.input["command"]?.string, pass.covers(command, at: now())
        else { return false }
        self.pass = nil
        return true
    }

    package func exited() {
        calls.removeAll()
        last = nil
        refused.removeAll()
    }

    nonisolated static func oneLine(_ text: String, max: Int) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > max ? String(flat.prefix(max - 1)) + "…" : flat
    }
}
