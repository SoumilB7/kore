import AgentTools
import Foundation
import HostClient
import LinkProtocol
import src

/// The Always rules other chats' agents kept that a chat follows (`AgentRules`), in its Arsenal
/// popup: one "Agents' Always rules" row while there's any, each rule inside with who kept it, at
/// what tier, when, and Revoke. A box chat's are the box's (`ChatMeta.agentRules`); its Revoke
/// goes to the box.
@MainActor
package enum ArsenalAgentRules {
    package struct Row: Equatable {
        package let rule: String
        package let by: String
        package let tier: String
        package let at: Int64
        package let lapsed: Bool
    }

    /// The rules `chat` follows, none taken back.
    package static func rows(_ chat: Chat) -> [Row] {
        if chat.services.onBox {
            return ((chat.services as? BoxChatServices)?.link?.agentRules ?? []).map {
                Row(rule: $0.rule, by: $0.by, tier: $0.tier, at: $0.at, lapsed: $0.lapsed == true)
            }
        }
        return AgentRules.listed(provider: chat.providerID, folder: chat.folder.path, chat: chat.arsenalKey, home: chat.services.agentRulesHome)
            .filter { $0.revoked != true }
            .map { Row(rule: $0.rule, by: $0.by, tier: $0.tier, at: $0.at, lapsed: $0.lapsed == true) }
    }

    /// The owner's Revoke: the rule's record says so, and Claude's settings lose it (`AgentRules.revoke`);
    /// a box chat's, on its box.
    package static func revoke(_ rule: String, in chat: Chat) {
        UILog.event("agent-rule-revoked", ["chat": chat.id.uuidString, "rule": rule])
        if chat.services.onBox {
            (chat.services as? BoxChatServices)?.link?.revokeAgentRule(rule)
            return
        }
        do {
            try AgentRules.revoke(rule, provider: chat.providerID, folder: chat.folder.path, chat: chat.arsenalKey, home: chat.services.agentRulesHome)
        } catch {
            chat.note("Couldn't take back that rule: \(error.localizedDescription)")
            return
        }
        chat.services.agentRulesChanged(chat)
    }

    static func when(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// The popup's rows: nothing while the chat follows none.
    static func items(_ chat: Chat) -> [OptionItem] {
        let rows = rows(chat)
        guard !rows.isEmpty else { return [] }
        let children = rows.map { row -> OptionItem in
            let inner: [OptionItem] = [
                .fact("Kept by", row.by), .fact("At", ArsenalTier(rawValue: row.tier)?.title ?? row.tier), .fact("When", when(row.at)),
                .rule, OptionItem("Revoke", destructive: true) { revoke(row.rule, in: chat) },
            ]
            return OptionItem(KoreAlwaysRule.shown(row.rule), glyph: "checkmark.shield", key: row.lapsed ? "asks again" : nil, children: inner)
        }
        return [.rule, OptionItem("Agents' Always rules", key: "\(rows.count)", children: children)]
    }
}
