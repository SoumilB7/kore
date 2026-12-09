import AgentTools
import Foundation
import KoreCore

package struct BoxToolCall: Codable, Sendable, Equatable {
    package static let type = "agent.call"
    package var t = BoxToolCall.type
    package var id: String
    package var chatId: String
    package var tool: String
    package var args: JSONValue?

    package init(id: String, chatId: String, tool: String, args: JSONValue?) {
        self.id = id
        self.chatId = chatId
        self.tool = tool
        self.args = args
    }
}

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

package struct BoxServiceSend: Codable, Sendable, Equatable {
    package static let type = "service.send"
    package var t = BoxServiceSend.type
    package var service: String
    package var pass: String
    package var chat: String
    package var text: String
    package var when: String?

    package init(service: String, pass: String, chat: String, text: String, when: String? = nil) {
        self.service = service
        self.pass = pass
        self.chat = chat
        self.text = text
        self.when = when
    }
}

package struct BoxServiceAllow: Codable, Sendable, Equatable {
    package static let type = "service.allow"
    package var t = BoxServiceAllow.type
    package var request: ServiceRequest

    package init(_ request: ServiceRequest) { self.request = request }
}

package struct BoxAdminAsk: Codable, Sendable, Equatable {
    package static let type = "admin.ask"
    package var t = BoxAdminAsk.type
    package var what: String

    package init(_ what: String) { self.what = what }
}

package enum BoxTools {
    package static func encode(_ value: some Encodable) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    package static let tiers: Set<String> = ["watch", "own", "drive", "device"]

    package static let deviceCap = "arsenalDevice"
    package static let budgetsCap = "box-budgets"

    package static func said(_ tier: String?, caps: [String]) -> String? {
        tier == "device" && !caps.contains(deviceCap) ? "drive" : tier
    }
}
