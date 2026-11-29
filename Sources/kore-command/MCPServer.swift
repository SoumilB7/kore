import AgentTools
import Foundation

/// `kore mcp`: Kore as an MCP server on stdio (`MCPStdio`), which Kore gives every chat's CLI at
/// launch (`KoreReach`). Under a chat it lists every tool (`AgentTools`), whatever the chat's
/// access now: the CLI reads the list once, and the user may turn Arsenal on later. Each call is
/// one connection to Kore, which checks the chat's tier then: off, a call answers how the user
/// turns it on; below the tool's tier, which tier it needs. Outside Kore's chats it lists what
/// Kore allows.
enum MCPServer {
    typealias Object = AgentClient.Object

    static func run() -> Int32 { MCPStdio.run(list: listed, call: call) }

    /// The chat's pass: this runs under one of Kore's chats.
    static var inChat: Bool { !(ProcessInfo.processInfo.environment["KORE_AGENT_PASS"] ?? "").isEmpty }

    /// Under a chat, every tool; outside, those Kore allows now (none while it can't be reached).
    static func listed() -> [AgentTools.Tool] {
        if inChat { return AgentTools.tools() }
        guard let client = try? AgentClient() else { return [] }
        let commands = Set(client.welcome["commands"] as? [String] ?? [])
        return AgentTools.tools().filter { commands.contains($0.command) }
    }

    /// No socket: agent control is off in Kore (or, outside its chats, Kore may not be running).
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
            // As long as a box chat's call waits, less its link: a wait, a fork, a file.
            made.timeout(AgentTools.answerWait(tool.command, args))
            // Kore checks the tier too: this only says it in the agent's terms. At Off a chat is
            // welcomed for its own reminder alone; anything else says how Arsenal goes on.
            let allowed = made.welcome["commands"] as? [String] ?? []
            if !allowed.contains(tool.command) {
                let tier = made.welcome["tier"] as? String ?? "off"
                return MCPStdio.failure(tier == "off" ? AgentTools.offLine() : AgentTools.tierLine(tool.command, has: tier))
            }
            // Reports waiting for this chat come with any result: a note after its text.
            let data = try made.run(tool.command, args)
            return MCPStdio.success(AgentTools.withReports(AgentTools.text(data), made.reports))
        } catch .unreachable {
            return MCPStdio.failure(unreachableLine)
        } catch .refused(let code, let message) {
            // As a box chat's call says it (`AgentTools.answer`).
            return MCPStdio.failure(AgentTools.withReports(AgentTools.answer(["code": code, "message": message], box: false, inChat: inChat).text, client?.reports ?? []))
        } catch .timedOut {
            return MCPStdio.failure(AgentTools.noAnswerLine)
        } catch {
            return MCPStdio.failure("Kore closed the connection.")
        }
    }
}
