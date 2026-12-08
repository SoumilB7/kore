import AgentTools
import Foundation
import KoreCore

// Link 1.6, Arsenal on a box (`docs/link-1.4-box.md`): a box chat's agent uses Kore's `kore_app`
// tools on the Mac. The box's MCP server (`kore-host mcp`) asks kore-host over a local socket;
// kore-host passes the call to the Mac (`agent.call`), and the Mac, which alone decides, answers
// (`agent.result`). The tier the Mac holds goes to the box with each message (`ChatCall.arsenal`),
// so kore-host knows whether to give the chat's CLI the server.

/// Box to Mac: one tool call from a box chat's agent. `chatId` is the box's chat, as kore-host
/// found it from the caller's secret; the Mac checks it's one of its own tabs on this box.
package struct BoxToolCall: Codable, Sendable, Equatable {
    package static let type = "agent.call"
    package var t = BoxToolCall.type
    package var id: String
    package var chatId: String
    /// The MCP tool's name (`kore_list_chats`).
    package var tool: String
    package var args: JSONValue?

    package init(id: String, chatId: String, tool: String, args: JSONValue?) {
        self.id = id
        self.chatId = chatId
        self.tool = tool
        self.args = args
    }
}

/// Mac to box: a tool call's answer, as the agent reads it. `ok` false is the tool's error (a
/// refusal, a limit, Arsenal off). `code` is the agent channel's, when it refused.
package struct BoxToolResult: Codable, Sendable, Equatable {
    package static let type = "agent.result"
    package var t = BoxToolResult.type
    package var id: String
    package var ok: Bool
    package var code: String?
    package var text: String

    package init(id: String, ok: Bool, code: String? = nil, text: String) {
        self.id = id
        self.ok = ok
        self.code = code
        self.text = text
    }
}

/// On the box, `kore-host mcp` to the daemon (`agent.sock`): one call, with the chat's id and the
/// secret kore-host gave its CLI. The daemon answers with a `BoxToolResult` (its `id` empty) and
/// closes.
package struct BoxToolAsk: Codable, Sendable, Equatable {
    package static let type = "agent.ask"
    package var t = BoxToolAsk.type
    package var chatId: String
    package var pass: String
    package var tool: String
    package var args: JSONValue?

    package init(chatId: String, pass: String, tool: String, args: JSONValue?) {
        self.chatId = chatId
        self.pass = pass
        self.tool = tool
        self.args = args
    }
}

/// On the box, a service (no chat: a watcher, a cron job) to the daemon (`agent.sock`): one
/// message into a chat, with the name of its service grant and that grant's secret
/// (`kore-host allow <name> --service`). Only this socket takes it, never the link: the box
/// answers it itself, with a `BoxToolResult` (its `id` empty), and closes.
package struct BoxServiceSend: Codable, Sendable, Equatable {
    package static let type = "service.send"
    package var t = BoxServiceSend.type
    package var service: String
    package var pass: String
    /// The chat, by its id (full or short), never a title.
    package var chat: String
    package var text: String
    /// "now" or "queue" (`SendWhen`); the queue when absent.
    package var when: String?

    package init(service: String, pass: String, chat: String, text: String, when: String? = nil) {
        self.service = service
        self.pass = pass
        self.chat = chat
        self.text = text
        self.when = when
    }
}

/// `kore-host allow <name> --service …` on `agent.sock`: the box resolves `--to`, asks its owner
/// devices for the Allow card, and keeps the pass once one allows it. Answered with a
/// `BoxToolResult` (its `id` empty) once the owner has, or not.
package struct BoxServiceAllow: Codable, Sendable, Equatable {
    package static let type = "service.allow"
    package var t = BoxServiceAllow.type
    package var request: ServiceRequest

    package init(_ request: ServiceRequest) { self.request = request }
}

/// `kore-host devices allow|remove|rekey|forget-approval` asks the running box first: a chat's
/// process (its CLI and what it runs) never changes the devices (T5, F28). Answered with a
/// `BoxToolResult`.
package struct BoxAdminAsk: Codable, Sendable, Equatable {
    package static let type = "admin.ask"
    package var t = BoxAdminAsk.type
    package var what: String

    package init(_ what: String) { self.what = what }
}

/// How long a call waits for the Mac is `AgentTools.answerWait` and the link's margin, as kore-host
/// reckons it (`HostToolServer.wait`): the Mac's own callers wait as long, less the link.
package enum BoxTools {
    package static func encode(_ value: some Encodable) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    /// The tier ids the box takes in `ChatCall.arsenal`.
    package static let tiers: Set<String> = ["watch", "own", "drive", "device"]

    /// In a box's welcome: it takes `device` (Device, the owner, 2026-11-20). An older box
    /// keeps only the tiers it knows, so it's told `drive`: the Mac decides every call, and a
    /// fetch from another device is the Mac's to refuse.
    package static let deviceCap = "arsenalDevice"
    /// 0.3.14 (S2, F39): the box counts every call its chats make against their budgets, those it
    /// hands the Mac included; a Mac counts none of them again.
    package static let budgetsCap = "box-budgets"

    /// The tier as said to a box, by its welcome's caps.
    package static func said(_ tier: String?, caps: [String]) -> String? {
        tier == "device" && !caps.contains(deviceCap) ? "drive" : tier
    }
}
