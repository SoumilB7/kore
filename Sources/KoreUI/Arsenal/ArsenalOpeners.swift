import AppKit
import Foundation
import HostClient
import KoreCore
import LinkProtocol
import src

/// Tabs an agent opens are its own to keep tidy, like sub-agents (the owner via Kore-main,
/// 2026-11-30): each knows the chat that opened it (`Chat.opener`), opens beside that chat, and
/// is the user's once they take it over.
extension Workspace {
    /// What names a chat as an opener across a relaunch: a box's chat by its id there; a chat
    /// here by its CLI session (its History id); one with neither yet, by this run's id.
    package static func openerKey(_ chat: Chat) -> String {
        (chat.services as? BoxChatServices)?.chatId ?? chat.listedId ?? chat.id.uuidString
    }

    /// Chats' records of who sent their messages (`ArsenalRecords`): a box's chats kept here by
    /// their id there, as `BoxOpeners` keeps their openers; none from tests or dev runs.
    static func keepsSenders() {
        Chat.boxKey = { ($0.services as? BoxChatServices)?.chatId }
        Chat.boxAlias = { ($0.services as? BoxChatServices)?.connection.alias }
        LinkProjection.deviceName = { NodeNames.name($0) }
        ArsenalRecords.persists = { Workspace.persists(URL(fileURLWithPath: "/")) }
    }

    /// The tab of the chat a message's tag or a report's chip names, to the front, in its own
    /// window: found by its key, else (a report Kore kept no record of) by its short id or name.
    @discardableResult
    package static func showSender(_ sender: MessageSender) -> Bool {
        // A service has no tab.
        guard !sender.isService else { return false }
        let windows = openWindows()
        let chats = windows.flatMap { window in window.tabs.compactMap { $0.agent == nil ? $0.chat : nil }.map { (window, $0) } }
                guard let (window, chat) = chats.first(where: { $0.1.arsenalSenderKey == sender.key || $0.1.id.uuidString == sender.key })
            ?? chats.first(where: { $0.1.shortID == sender.short })
            ?? chats.first(where: { Chat.senderName($0.1.title) == sender.name })
        else { return false }
        guard window.arsenalShow(chat) else { return false }
        window.window?.makeKeyAndOrderFront(nil)
        return true
    }

    /// A tab an agent opened: where it goes. `to` as kore_arrange places tabs; else just after
    /// the caller's tab (after its group, when it's in one), past the tabs and groups it opened
    /// there already: its children beside it, in the order they came. A caller in another
    /// window: the tab stays where it opened. Why not, when `to` names nothing here.
    package func arsenalSettle(_ chat: Chat, to place: String?, by caller: Chat) -> String? {
        guard let tab = tab(of: chat) else { return nil }
        if let place = place?.trimmingCharacters(in: .whitespaces), !place.isEmpty {
            if let refusal = Self.arsenalPlaceRefusal(place) { return refusal }
            return arsenalPlace(place, moving: [tab], group: nil)
        }
        guard let own = self.tab(of: caller), own !== tab else { return nil }
        let rest = tabs.filter { $0 !== tab }
        guard var at = rest.firstIndex(where: { $0 === own }) else { return nil }
        // Past the caller's own group.
        if let group = tabGroups.member[own.id] {
            at = (rest.lastIndex { tabGroups.member[$0.id] == group } ?? at)
        }
        at += 1
        // Past what it opened there already: its tabs, and its groups whole.
        let key = Self.openerKey(caller)
        while at < rest.count {
            let next = rest[at]
            if let group = tabGroups.group(of: next.id), group.madeBy == caller.id.uuidString {
                at = (rest.lastIndex { tabGroups.member[$0.id] == group.id } ?? at) + 1
            } else if tabGroups.member[next.id] == nil, next.chat?.isHelper(of: key) == true {
                at += 1
            } else {
                break
            }
        }
        moveTab(tab, to: at, group: nil)
        return nil
    }

    /// Why `place` isn't one of kore_arrange's places.
    static func arsenalPlaceRefusal(_ place: String) -> String? {
        let lower = place.lowercased()
        if ["start", "end"].contains(lower) || lower.hasPrefix("before:") || lower.hasPrefix("after:") { return nil }
        return "to is start, end, before:<tab or group> or after:<tab or group>."
    }

    /// The user put these tabs into a group of theirs (a drag, a tab's menu, a phone), or made a
    /// group theirs: its chats are the user's now, no agent's to tidy.
    package func userTookOver(_ moved: [ChatTab]) {
        for tab in moved {
            guard let group = tabGroups.group(of: tab.id), group.madeBy == nil else { continue }
            tab.chat?.takeOver()
        }
    }

    /// A group the user made theirs (renamed, recoloured): its tabs with it.
    package func userTookOver(group: UUID) {
        userTookOver(members(of: group))
    }
}

/// A box's chats' openers, kept on this Mac by the box's chat id (a box window's tabs come from
/// the box, not from this Mac's saved tabs), as `BoxReminders` keeps their reminders.
@MainActor
enum BoxOpeners {
    private static func key(_ alias: String) -> String { "boxOpeners." + alias }

    private static func all(_ alias: String) -> [String: ArsenalOpener] {
        UserDefaults.standard.data(forKey: key(alias)).flatMap { try? JSONDecoder().decode([String: ArsenalOpener].self, from: $0) } ?? [:]
    }

    /// The chat's opener now, kept (or let go).
    static func keep(_ chat: Chat) {
        guard Workspace.persists(URL(fileURLWithPath: "/")), let services = chat.services as? BoxChatServices, !services.mirror,
            let id = services.chatId
        else { return }
        let alias = services.connection.alias
        var kept = all(alias)
        kept[id] = chat.opener
        // Bounded: past 500 (chats an agent opened on that box), some let go.
        if kept.count > 500 { kept = Dictionary(uniqueKeysWithValues: kept.prefix(500).map { ($0.key, $0.value) }) }
        if kept.isEmpty {
            UserDefaults.standard.removeObject(forKey: key(alias))
        } else {
            UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: key(alias))
        }
    }

    static func kept(alias: String, id: String) -> ArsenalOpener? {
        guard Workspace.persists(URL(fileURLWithPath: "/")) else { return nil }
        return all(alias)[id]
    }
}
