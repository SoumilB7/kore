import Foundation
import KoreCore

package struct AgentLog: Sendable {
    package enum Source: String, Sendable {
        case notification
        case taskUpdate = "task update"
        case toolResult = "tool_result"
        case toolResultError = "tool_result error"
        case fileStoppedByUser = "file meta stoppedByUser"
        case fileStopMarker = "file stop marker"
        case fileFinished = "file finished"
        case fileStaleness = "file staleness"
        case turnInterrupt = "turn interrupt"
        case replay
        case accountSwitch = "account switch"
        case cliExited = "cli exited"
        case agentItem = "agent item"
        case childTurn = "child turn"
    }

    package let log: KoreLog

    package init(_ log: KoreLog = .named("agents")) { self.log = log }

    package static let shared = AgentLog()

    package func spawned(_ cli: String, chat: String?, agent: String, name: String, background: Bool, parent: String?) {
        log.write(
            "spawned",
            [
                "cli": cli, "chat": chat ?? "-", "turn": LogTurns.turn(chat), "agent": agent, "mode": background ? "background" : "foreground",
                "parent": parent ?? "main",
            ])
    }

    package func status(_ cli: String, chat: String?, agent: String, from: String = "running", to: String, source: Source, via: String? = nil) {
        log.write(
            to == "failed" ? .warn : .info, "status",
            [
                "cli": cli, "chat": chat ?? "-", "turn": LogTurns.turn(chat), "agent": agent, "from": from, "to": to, "source": source.rawValue,
                "via": via,
            ])
    }

    package func resumed(_ cli: String, chat: String?, agent: String, via: String? = nil) {
        log.write("resumed", ["cli": cli, "chat": chat ?? "-", "turn": LogTurns.turn(chat), "agent": agent, "via": via])
    }

    package func backgrounded(_ cli: String, chat: String?, agent: String) {
        log.write("backgrounded", ["cli": cli, "chat": chat ?? "-", "turn": LogTurns.turn(chat), "agent": agent])
    }

    package static func name(_ status: AgentStatus) -> String {
        switch status {
        case .completed: "done"
        case .failed: "failed"
        case .stopped: "stopped"
        }
    }
}
