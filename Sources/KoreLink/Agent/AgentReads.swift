import Foundation
import HostClient
import KoreCore
import KoreUI
import LinkProtocol
import src

/// Kore's state as the agent channel's values: Watch's reads, built from what the local link
/// already reads (`LinkSnapshot`), plain text instead of render trees.
@MainActor
enum AgentReads {
    /// The most of a row's text sent; `textLen` says how long it was.
    static let textCap = 16 * 1024
    /// Rows `tx.read` gives by default, and at most.
    static let page = 20
    static let pageMax = 200
    /// The most of a card's questions sent, and of each one's options.
    static let questionsMax = 16
    static let optionsMax = 32
    /// Rows a follow starts with, and how far back it looks for changes.
    static let followWindow = 40

    static func short(_ id: String) -> String { AgentRefs.short(id) }

    /// The windows a caller sees: a closed one can stay in `Workspace.all` until it's freed.
    static func workspaces() -> [Workspace] { LinkSnapshot.workspaces().filter { !$0.isClosed } }

    static func workspace(of chat: Chat) -> Workspace? { workspaces().first { LinkSnapshot.chats($0).contains { $0 === chat } } }

    static func chatsByID() -> [String: Chat] {
        var out: [String: Chat] = [:]
        for workspace in workspaces() {
            for chat in LinkSnapshot.chats(workspace) { out[chat.id.uuidString] = chat }
        }
        return out
    }

    /// The open chats a caller may read, window by window, tab order: those in the folder of the
    /// caller's own chat, those it opened (or its chats did) in another folder's window, a box's
    /// too (`kore new --folder`: its Arsenal is off, but it's the caller's to follow; they were
    /// in no list, 2026-11-29), and those whose own access is above Off. A caller outside Kore's
    /// chats has no folder and opened none, so only the last. A chat at Device reads every chat
    /// Kore holds, whatever its folder or switch (the owner, 2026-12-06: "Device sees all"); what
    /// it may do to one on another device is still `AgentChannel.onDevice`'s.
    static func readable(own: String?) -> [Chat] {
        if let own, AgentGrants.tier(chat: own) >= .device { return workspaces().flatMap(LinkSnapshot.chats) }
        let caller = own.flatMap { chatsByID()[$0] }
        let home = caller.flatMap(workspace(of:))?.folder.standardizedFileURL.path
        return workspaces().flatMap { w -> [Chat] in
            let same = w.folder.standardizedFileURL.path == home
            return LinkSnapshot.chats(w).filter { chat in
                same || AgentGrants.tier(chat: chat.id.uuidString) != .off || caller.map { chat !== $0 && chat.arsenalStarted(by: $0) } == true
            }
        }
    }

    static func title(_ text: String) -> String { LinkSnapshot.capped(text, LinkSnapshot.inputCap).text }

    static func state(_ chat: Chat) -> String {
        switch chat.attention {
        case .waiting: "needs-you"
        case .failed: "failed"
        case .stuck: "stuck"
        case .working: "working"
        case .idle: "idle"
        }
    }

    static func chat(_ chat: Chat, in workspace: Workspace?, own: String?, openers: Openers? = nil) -> AgentChat {
        let id = chat.id.uuidString
        let openers = openers ?? Openers(own: own)
        // Another device's chat, below Device: no folder (F21), as its window shows none.
        let caller = own.flatMap { chatsByID()[$0] }
        let device = (own.map { AgentGrants.tier(chat: $0) } ?? AgentGrants.external) >= .device
        let seen = device || AgentChannel.sameDevice(chat.device, caller?.device)
        let opener = chat.opener?.by
        let mode = chat.provider.modes.first { $0.id == chat.controls.mode }
        let folder = workspace?.folder ?? chat.folder
        return AgentChat(
            id: id, short: short(id), title: title(chat.title), provider: chat.provider.id,
            folder: seen ? workspace?.boxFolder ?? LinkSnapshot.homeRelative(folder.path) : nil,
            window: workspace?.windowName ?? folder.lastPathComponent, state: state(chat), mode: chat.controls.mode, modeLabel: mode?.label,
            planOn: chat.provider.planToggle != nil ? chat.controls.planMode : nil, model: chat.controls.currentModel?.name,
            queued: chat.queuedCount + chat.heldCount, cards: LinkSnapshot.cards(chat).count, own: id == own ? true : nil,
            alwaysAllowed: chat.alwaysAllowed ? true : nil, openedBy: opener.flatMap { openers.shorts[ArsenalKeys.current($0)] },
            mine: openers.caller.map(chat.isHelper(of:)) == true ? true : nil, device: deviceId(chat.device))
    }

    /// A device by Kore's id (F13): a box's link's, or this Mac's (nil) own; nil while unknown.
    static func deviceId(_ device: HostConnection?) -> String? {
        guard let device else { return MacNet.shared?.device?.uuidString.lowercased() }
        return device.boxDevice?.uuidString.lowercased()
    }

    /// Who opened what, for `chats.list`: each open chat's short id by its opener key, and the
    /// caller's key (`Workspace.openerKey`).
    struct Openers {
        var shorts: [String: String] = [:]
        var caller: String?

        @MainActor init(own: String?) {
            for chat in AgentReads.chatsByID().values { shorts[ArsenalKeys.current(Workspace.openerKey(chat))] = AgentReads.short(chat.id.uuidString) }
            caller = own.flatMap { AgentReads.chatsByID()[$0] }.map(Workspace.openerKey)
        }
    }

    /// Every chat this caller may read, window by window, tab order; `scope`: one window's.
    static func chats(own: String?, scope: String? = nil) -> [AgentChat] {
        let openers = Openers(own: own)
        return readable(own: own).compactMap { chat in
            let window = workspace(of: chat)
            guard window.map({ named($0, scope) }) ?? (scope == nil) else { return nil }
            return Self.chat(chat, in: window, own: own, openers: openers)
        }
    }

    /// Each window's strip as `chats.list` gives it: the caller's own whole, another only the
    /// tabs of the chats it may read (no files, boards or sub-agents' tabs). Every open window on
    /// the caller's device is listed, with its folder, a minimised one marked (one left out hid
    /// the chats a box chat had opened there, 2026-12-06); another device's, below Device, only
    /// with a chat it may read and without its folder (Edge Cases, 2026-12-06: a box chat at Read
    /// learnt every Mac project open). `scope`: one window.
    static func windows(own: String?, scope: String? = nil) -> [AgentWindow] {
        let shown = Set(readable(own: own).map(ObjectIdentifier.init))
        let caller = own.flatMap { chatsByID()[$0] }
        let home = caller.flatMap(workspace(of:))
        let device = (own.map { AgentGrants.tier(chat: $0) } ?? AgentGrants.external) >= .device
        return workspaces().compactMap { window in
            guard named(window, scope) else { return nil }
            let here = window === home
            let view = window.arsenalView(whole: here) { shown.contains(ObjectIdentifier($0)) }
            let seen = device || AgentChannel.sameDevice(window.device, caller?.device)
            guard seen || !view.tabs.isEmpty else { return nil }
            let groups = view.groups.map { AgentWindow.Group(name: $0.name, by: $0.by, folded: $0.folded ? true : nil, tabs: $0.tabs) }
            return AgentWindow(
                name: view.name, folder: seen ? window.boxFolder ?? LinkSnapshot.homeRelative(window.folder.path) : nil, minimised: window.isMinimised ? true : nil,
                selected: view.selected, tabs: view.tabs, groups: groups.isEmpty ? nil : groups,
                other: view.other.isEmpty ? nil : view.other, here: here ? true : nil, device: deviceId(window.device))
        }
    }

    /// A window `scope` names (its name, or its folder as listed); every one when nil. A box
    /// window's name is its box and folder ("mybox · ~"), and its folder either of the box's
    /// spellings ("mybox:~", "mybox:/home/me").
    static func named(_ window: Workspace, _ scope: String?) -> Bool {
        guard let scope = scope?.trimmingCharacters(in: .whitespaces).lowercased(), !scope.isEmpty else { return true }
        let names = window.boxFolder == nil ? [window.windowName, LinkSnapshot.homeRelative(window.folder.path)] : [window.windowName] + window.boxFolders
        return names.contains { $0.lowercased() == scope }
    }

    static func detail(_ chat: Chat, own: String?) -> AgentChatDetail {
        let workspace = workspace(of: chat)
        let context = chat.agentContext.map { c in
            AgentChatDetail.Context(used: c.used, window: c.window, pct: chat.linkControlState.contextPct)
        }
        return AgentChatDetail(
            chat: self.chat(chat, in: workspace, own: own), session: chat.sessionId, effort: chat.linkControlState.effort, context: context,
            rows: chat.transcript.entries.count, pending: cards(chat))
    }

    /// A chat's reminder, if it has one, as `reminders.list` gives it.
    static func reminder(_ chat: Chat) -> AgentReminders.Reminder? {
        guard let r = chat.reminder else { return nil }
        let id = chat.id.uuidString
        let now = chat.reminders.clock.now
        let by: String? = switch r.setBy {
        case .user: nil
        case .chat(let name): name
        }
        return AgentReminders.Reminder(
            chat: id, short: short(id), title: title(chat.title), at: ISO8601DateFormatter().string(from: r.at),
            shown: Chat.remindShown(r.at, now: now), due: chat.reminderDue ? "due" : Chat.remindIn(r.at, now: now), note: r.note, by: by)
    }

    static func cards(_ chat: Chat) -> [AgentCard] {
        let id = chat.id.uuidString
        return LinkSnapshot.cards(chat).map { card in
            AgentCard(
                chat: id, chatShort: short(id), chatTitle: title(chat.title), id: card.id, kind: card.kind.rawValue, title: LinkSnapshot.capped(card.title, LinkSnapshot.inputCap).text,
                detail: card.detail.map { LinkSnapshot.capped($0, LinkSnapshot.bodyCap).text }, body: card.body.map { LinkSnapshot.capped($0, LinkSnapshot.bodyCap).text },
                questions: card.questions?.prefix(questionsMax).map { question in
                    .init(
                        text: LinkSnapshot.capped(question.text, LinkSnapshot.bodyCap).text,
                        options: question.options.prefix(optionsMax).map { LinkSnapshot.capped($0.label, LinkSnapshot.inputCap).text })
                })
        }
    }

    static func row(_ e: TranscriptStore.Entry, folder: URL) -> AgentRow {
        let kind: String =
            switch e.kind {
            case .user: "user"
            case .answer: "answer"
            case .thinking: "thinking"
            case .plan: "plan"
            case .tool: "tool"
            case .agent: "agent"
            case .notice: "notice"
            case .peer: "peer"
            case .divider: "divider"
            case .mode: "mode"
            case .summary: "summary"
            }
        let text = LinkSnapshot.capped(e.text, textCap)
        var tool: AgentRow.Tool?
        if e.kind == .tool, let name = e.toolName {
            tool = AgentRow.Tool(
                name: name, summary: e.summary.map { LinkSnapshot.capped($0, LinkSnapshot.inputCap).text }, path: e.path.map { LinkSnapshot.relative($0, to: folder) },
                input: e.input.map { LinkSnapshot.capped($0, LinkSnapshot.inputCap).text }, result: e.result.map(LinkSnapshot.headAndTail))
        }
        return AgentRow(
            id: e.id.uuidString, kind: kind, turn: e.turn, text: e.text.isEmpty ? nil : text.text, textLen: text.cut ? text.length : nil,
            tool: tool, agent: e.agent?.name, done: e.done, error: e.isError ? true : nil, stopped: e.stopped ? true : nil)
    }

    /// Up to `last` rows ending before the row `before` (the newest when nil).
    static func rows(_ chat: Chat, last: Int?, before: String?) -> AgentRows {
        let entries = chat.transcript.entries
        let end = before.flatMap { id in entries.firstIndex { $0.id.uuidString == id } } ?? entries.count
        let count = min(max(last ?? page, 1), pageMax)
        let start = max(0, end - count)
        return AgentRows(chat: chat.id.uuidString, rows: entries[start..<end].map { row($0, folder: chat.folder) }, more: start > 0)
    }

    /// A row a follow sends: it's finished, or of a kind that doesn't stream. The rest wait for
    /// the turn to end, so a growing answer isn't encoded again every tenth of a second.
    static func settled(_ e: TranscriptStore.Entry) -> Bool {
        switch e.kind {
        case .user, .notice, .peer, .divider, .mode, .summary: true
        default: e.done || e.stopped || e.isError
        }
    }

    /// What a row looks like now, cheaply: a follow resends a row whose mark changed.
    static func mark(_ e: TranscriptStore.Entry) -> Int {
        var h = Hasher()
        h.combine(e.text.utf8.count)
        h.combine(e.result?.utf8.count ?? -1)
        h.combine(e.input?.utf8.count ?? -1)
        h.combine(e.summary)
        h.combine(e.done)
        h.combine(e.isError)
        h.combine(e.stopped)
        h.combine(e.agent?.statusName)
        return h.finalize()
    }

    static func history(_ workspace: Workspace, query: String?, archived: Bool, offset: Int) -> AgentHistory {
        let (sessions, more) = LinkSnapshot.history(workspace, query: query, archived: archived, offset: offset)
        let format = ISO8601DateFormatter()
        // Short ids are each their own among the whole History, not just this page.
        let all = workspace.linkSessions.map(\.id)
        return AgentHistory(
            folder: workspace.boxFolder ?? LinkSnapshot.homeRelative(workspace.folder.path),
            sessions: sessions.map {
                AgentSession(
                    id: $0.id, provider: $0.provider, title: title($0.title),
                    updated: format.string(from: Date(timeIntervalSince1970: Double($0.updatedAt) / 1000)), archived: $0.archived, open: $0.open,
                    short: AgentRefs.short($0.id, among: all))
            }, more: more)
    }
}
