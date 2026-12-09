import AgentTools
import Foundation
import HostClient
import KoreCore
import KoreUI
import LinkProtocol
import src

@MainActor
enum AgentBoxCalls {
    static func install() {
        HostConnection.toolCalls = { connection, call in await answer(connection, call) }
    }

    package static func answer(_ connection: HostConnection, _ call: BoxToolCall) async -> BoxToolResult {
        func refused(_ code: AgentCode, _ text: String) -> BoxToolResult { BoxToolResult(id: call.id, ok: false, code: code.rawValue, text: text) }
        guard let chat = AgentReads.chatsByID().values.first(where: { $0.boxPlace?.connection === connection && $0.boxPlace?.chatId == call.chatId })
        else { return refused(.noChat, "That chat isn't open in Kore on the Mac.") }
        let tier = AgentGrants.tier(chat: chat.id.uuidString)
        let channel = AgentChannel.current
        let given = (try? call.args?.encoded()).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
        if let (code, text) = ArsenalRules.refusal(tool: call.tool, tier: channel == nil ? .off : tier, box: true, folder: given["folder"] != nil, own: channel != nil) {
            return refused(code, text)
        }
        guard let channel, let tool = AgentTools.tool(call.tool, box: true) else { return refused(.denied, AgentTools.offLine(box: true)) }
        let line = await channel.boxCall(
            chat: chat.id.uuidString, tool.command, AgentTools.arguments(tool, given), counted: !connection.caps.contains(BoxTools.budgetsCap))
        return result(line, id: call.id)
    }

    static func result(_ line: Data, id: String) -> BoxToolResult { ArsenalRules.result(line, id: id) }
}
