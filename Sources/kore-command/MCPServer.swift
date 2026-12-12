import AgentTools
import Foundation

enum MCPServer {
    typealias Object = AgentClient.Object

    static func run() -> Int32 { MCPStdio.run(list: listed, call: call) }

    static var inChat: Bool { !(ProcessInfo.processInfo.environment["KORE_AGENT_PASS"] ?? "").isEmpty }

    static func listed() -> [AgentTools.Tool] {
        if inChat { return AgentTools.tools() }
        guard let client = try? AgentClient() else { return [] }
        let commands = Set(client.welcome["commands"] as? [String] ?? [])
        return AgentTools.tools().filter { commands.contains($0.command) }
    }

    static var unreachableLine: String {
        inChat ? "Kore's agent control is off, so Arsenal is off for this chat. " + AgentTools.howLine
            : "Kore isn't running, or agent control is off."
    }

    static func call(_ name: String, _ arguments: Object) -> Object {
        guard let tool = AgentTools.tool(name) else { return MCPStdio.failure("No such tool: \(name).") }
        let args = AgentTools.arguments(tool, arguments)
        var client: AgentClient?
        do {
            let made = try AgentClient()
            client = made
            made.timeout(AgentTools.answerWait(tool.command, args))
            let allowed = made.welcome["commands"] as? [String] ?? []
            if !allowed.contains(tool.command) {
                let tier = made.welcome["tier"] as? String ?? "off"
                return MCPStdio.failure(tier == "off" ? AgentTools.offLine() : AgentTools.tierLine(tool.command, has: tier))
            }
            let data = try made.run(tool.command, args)
            return MCPStdio.success(AgentTools.withReports(AgentTools.text(data), made.reports))
        } catch .unreachable {
            return MCPStdio.failure(unreachableLine)
        } catch .refused(let code, let message) {
            return MCPStdio.failure(AgentTools.withReports(AgentTools.answer(["code": code, "message": message], box: false, inChat: inChat).text, client?.reports ?? []))
        } catch .timedOut {
            return MCPStdio.failure(AgentTools.noAnswerLine)
        } catch {
            return MCPStdio.failure("Kore closed the connection.")
        }
    }
}
