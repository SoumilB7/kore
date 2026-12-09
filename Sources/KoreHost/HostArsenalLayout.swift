import AgentTools
import Foundation
import LinkProtocol
import src

/// A box's own Arsenal once the box lays out its windows (0.3.14 S6c; F20, D3, D9, the parity
/// table's rows 10, 11 and 33): what a box chat opens is placed in its box window by the Mac's
/// rules (`ArsenalStrip`: beside its opener, past what it opened there, in the group it names,
/// a user's group left as it is), `kore_arrange` arranges the caller's box window, and a box
/// chat's reminder is set, cleared and listed here, in its record. Before the switch the Mac
/// does all of it, as before.
extension HostDaemon {
    /// A window's tabs and groups as Arsenal arranges them: in the order its viewers see.
    func strip(_ windowId: String) -> ArsenalStrip? {
        guard let (_, window, kept) = shownLayout(windowId) else { return nil }
        var names: [String: String] = [:]
        var ids: [String: String] = [:]
        var member: [String: String] = [:]
        for tab in window.tabs {
            if let chatId = tab.chatId {
                names[tab.id] = AgentRefs.short(chatId)
                ids[tab.id] = chatId
            }
            if let group = tab.groupId { member[tab.id] = group }
        }
        let shown = Set(member.values)
        let groups = (kept.groups ?? []).filter { shown.contains($0.id) }.map {
            ArsenalStrip.Group(id: $0.id, name: $0.name, color: $0.color, folded: $0.folded, madeBy: $0.madeBy)
        }
        return ArsenalStrip(tabs: window.tabs.map(\.id), groups: groups, member: member, front: window.activeTabId, names: names, ids: ids)
    }

    /// A change to a window's strip, kept when it changed anything (made on the box: `edit`).
    func arranging<R>(_ windowId: String, _ change: (inout ArsenalStrip) -> R) -> R? {
        guard let before = strip(windowId) else { return nil }
        var strip = before
        let result = change(&strip)
        guard strip.tabs != before.tabs || strip.groups != before.groups || strip.member != before.member else { return result }
        edit(windowId) { kept, _ in
            kept.order = strip.tabs
            kept.chatIds = strip.tabs.compactMap { strip.ids[$0] }
            kept.groups = strip.groups.map {
                LayoutGroup(id: $0.id, name: $0.name, color: $0.color, folded: $0.folded, tabIds: strip.members(of: $0.id), madeBy: $0.madeBy)
            }
        }
        return result
    }

    static func newGroupID() -> String { "g_" + short() }

    /// A chat an agent opened (`opened`; else one open already), placed in its box window: where
    /// `to` says, or beside its opener; then in the group `group` names. What its answer adds.
    /// (A window it needs that the box hadn't laid out was made on the box as it opened: D3,
    /// `HostLayoutStore.noteWindows`.)
    func arsenalPlaced(_ chat: HostChat, opened: Bool, _ args: AgentArgs, by hc: HostChat) -> String {
        guard layoutActive else { return "" }
        let windowId = Self.windowID(chat.record.folder)
        let tab = LayoutWindow.chatTab(chat.id)
        var said = ""
        if opened, chat !== hc {
            let caller = Self.windowID(hc.record.folder) == windowId ? LayoutWindow.chatTab(hc.id) : nil
            let helpers = Set(chats.filter { $0.isHelper(of: hc.id) }.map { LayoutWindow.chatTab($0.id) })
            let refusal = arranging(windowId) { $0.settle(tab, to: args.to, caller: caller, made: { $0 == hc.id }, helper: helpers.contains) } ?? nil
            if let refusal { said += " " + refusal }
        } else if args.to != nil {
            said += " It was open: it stays where it is (kore_arrange moves it)."
        }
        guard let group = args.group else { return said }
        let joined = arranging(windowId) { $0.join(tab, group: group, by: hc.id, front: args.silent != true, id: Self.newGroupID()) }
        switch joined {
        case .success(let line)?: return said + " " + line
        case .failure(let refusal)?: return said + " " + refusal.message
        case nil: return said
        }
    }

    /// `kore_arrange` in the caller's own box window (`ArsenalStrip.arrange`); a tab another box
    /// window has is refused with that reason. `show`: the tab comes forward on the Mac the
    /// window is shown on, if one is.
    func arrangeTabs(_ hc: HostChat, _ args: AgentArgs) -> Data {
        let tabs = args.tabs ?? []
        guard tabs.allSatisfy({ $0.utf8.count <= 64 }), [args.group, args.to, args.name].allSatisfy({ ($0 ?? "").utf8.count <= 256 }) else {
            return Self.failed(.invalid, "Tab ids, group names and places are short.")
        }
        let windowId = Self.windowID(hc.record.folder)
        let ask = ArsenalStrip.Ask(
            tabs: tabs, group: args.group, to: args.to, fold: args.fold, name: args.name, ungroup: args.ungroup ?? false, show: args.show ?? false,
            asked: args.asked ?? false)
        let others = windows.filter { $0.id != windowId }.flatMap(\.tabs).compactMap(\.chatId)
        let elsewhere = { (ref: String) in others.contains { $0.lowercased() == ref || AgentRefs.short($0) == ref } }
        let name = Self.boxName + " · " + (windows.first { $0.id == windowId }?.path ?? URL(fileURLWithPath: hc.record.folder).lastPathComponent)
        var front: String?
        let outcome = arranging(windowId) { strip -> Result<String, ArsenalRefusal> in
            let outcome = strip.arrange(ask, by: hc.id, window: name, id: Self.newGroupID(), elsewhere: elsewhere)
            front = strip.front
            return outcome
        } ?? .failure(.init("This chat's window isn't on \(Self.boxName) any more."))
        if case .success = outcome, ask.show, let chatId = front.flatMap({ $0.hasPrefix("t_") ? String($0.dropFirst(2)) : nil }), let mac = shower(of: windowId) {
            mac.select(windowId: windowId, chatId: chatId)
        }
        return Self.done(outcome, hc)
    }

    /// The groups of a box window as `chats.list` gives a Mac's: those with a tab the caller may
    /// see, its maker by its short id (or "user").
    func agentGroups(_ window: LinkWindow, shows: (String) -> Bool) -> [AgentWindow.Group]? {
        guard layoutActive, let groups = window.groups, !groups.isEmpty else { return nil }
        let listed = groups.compactMap { group -> AgentWindow.Group? in
            let ids = window.tabs.filter { $0.groupId == group.id }.compactMap(\.chatId).filter(shows).map(AgentRefs.short)
            guard let first = ids.first else { return nil }
            return AgentWindow.Group(
                name: group.name.isEmpty ? "@" + first : group.name, by: group.madeBy.map(AgentRefs.short) ?? "user", folded: group.folded ? true : nil, tabs: ids)
        }
        return listed.isEmpty ? nil : listed
    }

    // MARK: Reminders (D9, D10; the parity table's row 11)

    /// `chat.remind` and `chat.unremind` on a box chat, once the box keeps its reminders: the
    /// caller's own at any tier, another it drives (`AgentChannel.remindable`).
    func remind(_ hc: HostChat, _ name: String, _ args: AgentArgs) -> Data {
        resolved(args.chat ?? ".", hc) { target in
            if target !== hc {
                guard tier(hc) >= .own else {
                    return Self.failed(
                        .tier,
                        "Another chat's reminder needs Arsenal's \(AgentTools.tierName("own")) tier; this chat has \(AgentTools.tierName(tier(hc).rawValue)). "
                            + AgentTools.howLine)
                }
                if let refused = drivable(target, hc) { return refused }
            }
            let now = HostChat.now()
            let current = target.record.reminder?.chatReminder
            let shown = target === hc ? "this chat" : "“\(Self.title(target.title))”"
            if name == AgentCommand.unremind.name {
                switch Chat.arsenalUnreminder(current, name: shown, now: now) {
                case .failure(let refusal): return Self.failed(.refused, refusal.message)
                case .success(let line):
                    if current != nil { setReminder(target, nil) }
                    return Self.ok(AgentDone(chat: target.id, message: line))
                }
            }
            if [args.after, args.at, args.note].contains(where: { ($0?.utf8.count ?? 0) > 1024 }) {
                return Self.failed(.invalid, "Too long: say when, and a note of \(Chat.remindNoteMax) characters at most.")
            }
            switch Chat.arsenalReminder(current, after: args.after, at: args.at, note: args.note, by: Self.title(hc.title), name: shown, now: now) {
            case .failure(let refusal): return Self.failed(.refused, refusal.message)
            case .success(let (set, line)):
                var slot = LinkReminder(set)
                slot.by = slot.by.map { String($0.prefix(LinkReminder.maxLine)) }
                slot.zone = TimeZone.current.identifier
                setReminder(target, slot)
                return Self.ok(AgentDone(chat: target.id, message: line))
            }
        }
    }

    /// `reminders.list`: the box chats' reminders the caller may read (at Off, its own).
    func reminderList(_ hc: HostChat) -> Data {
        let now = HostChat.now()
        let shown = tier(hc) == .off ? [hc] : readable(hc)
        let listed = shown.compactMap { chat -> AgentReminders.Reminder? in
            guard chat.record.reminderGen != nil, let slot = chat.record.reminder else { return nil }
            let at = slot.chatReminder.at
            return AgentReminders.Reminder(
                chat: chat.id, short: AgentRefs.short(chat.id), title: Self.title(chat.title), at: ISO8601DateFormatter().string(from: at),
                shown: Chat.remindShown(at, now: now), due: slot.firedAt != nil ? "due" : Chat.remindIn(at, now: now), note: slot.note, by: slot.by)
        }
        return Self.ok(AgentReminders(reminders: listed))
    }
}
