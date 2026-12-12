import AgentTools
import Foundation

package enum ArsenalRules {
    package static func refusal(tool name: String, tier: AgentTier, box: Bool, folder: Bool = false, own: Bool = false) -> (code: AgentCode, text: String)? {
        if tier == .off, own, let tool = AgentTools.tool(name, box: box), AgentCommand.atOff.contains(where: { $0.name == tool.command }) { return nil }
        guard tier != .off else { return (.denied, AgentTools.offLine(box: box)) }
        guard let tool = AgentTools.tool(name, box: box) else { return (.unknownCommand, "No such tool: \(name.prefix(64)).") }
        guard AgentCommand.allowed(tier).contains(where: { $0.name == tool.command }) else {
            if folder, tool.command == AgentCommand.new.name { return (.tier, AgentTools.folderTierLine(has: tier.rawValue)) }
            return (.tier, AgentTools.tierLine(tool.command, has: tier.rawValue))
        }
        return nil
    }

    package static func namesOwn(_ args: [String: Any]) -> Bool {
        guard let chat = args["chat"] else { return true }
        return (chat as? String).map { $0.trimmingCharacters(in: .whitespaces) == "." } ?? false
    }

    package static let perMinute = 30
    package static let strikes = 30
    package static let sendsPerMinute = 10
    package static let newPerHour = 10
    package static let madeOpen = 6
    package static let waitMax = 300
    package static let textMax = 64 * 1024

    package static func message(_ code: AgentCode) -> String {
        switch code {
        case .rateLimited: "Too many commands: \(perMinute) a minute."
        case .unknownCommand: "Kore has no such command."
        case .tier: "This chat's Kore access doesn't cover that."
        case .stopped: "Kore access is off for this caller."
        default: code.rawValue
        }
    }

    package static func freesUp(_ date: Date, now: Date = Date()) -> String {
        let minutes = max(1, Int((date.timeIntervalSince(now) / 60).rounded(.up)))
        let at = date.formatted(date: .omitted, time: .shortened)
        return minutes < 2 && date.timeIntervalSince(now) < 60
            ? "the next frees up in \(max(1, Int(date.timeIntervalSince(now).rounded(.up)))) s (at \(at))."
            : "the next frees up in \(minutes) min (at \(at))."
    }

    package static func encode(_ value: some Encodable) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return Data("{}".utf8) }
        return Data(AgentSecrets.mask(String(decoding: data, as: UTF8.self)).utf8)
    }

    package static func result(_ line: Data, id: String) -> BoxToolResult {
        let said = AgentTools.answer((try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:], box: true)
        return BoxToolResult(id: id, ok: said.ok, code: said.code, text: said.text)
    }
}
