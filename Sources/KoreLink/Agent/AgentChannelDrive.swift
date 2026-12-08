import AgentTools
import AppKit
import Darwin
import Foundation
import HostClient
import KoreCore
import KoreUI
import LinkProtocol
import src
import Tailnet

/// Drive's commands on the channel (`AgentTools` Drive): close, close a window, archive, new,
/// fork, arrange, open a past chat, and wait.
extension AgentChannel {
    /// A chat closed as its tab's close closes it (`Workspace.arsenalClose`), named by its full or
    /// short id only (`AgentRefs.resolveID`): titles repeat, so a title names none, and the ids that
    /// hold it come back to pick from. Never the caller's own; one it drives.
    func closeChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let ref = args.chat, !ref.isEmpty, ref.utf8.count <= 128 else {
            fail(client, id, .noChat, "Name the chat by its short id (kore ls) or its full id.")
            return nil
        }
        let chats = Dictionary(AgentReads.readable(own: client.chat).map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        let named = { (ids: [String]) in ids.compactMap { chats[$0] }.map { "\(AgentReads.short($0.id.uuidString)) “\(AgentReads.title($0.title))”" }.joined(separator: ", ") }
        let chat: Chat
        switch AgentRefs.resolveID(ref, chats: chats.values.map { (id: $0.id.uuidString, title: $0.title) }) {
        case .chat(let found):
            guard let found = chats[found] else {
                fail(client, id, .noChat, "That chat isn't open in Kore.")
                return nil
            }
            chat = found
        case .itself:
            fail(client, id, .refused, "A chat never closes itself.")
            return nil
        case .none:
            fail(client, id, .noChat, "No open chat has the id \u{201C}\(ref)\u{201D}.")
            return nil
        case .byTitle(let ids):
            fail(client, id, .ambiguous, "Close takes an id, never a title: " + named(ids))
            return nil
        case .ambiguous(let ids):
            fail(client, id, .ambiguous, "Several chats have that short id: give the full one. " + named(ids))
            return nil
        }
        let chatId = chat.id.uuidString
        guard chatId != client.chat else {
            fail(client, id, .refused, "A chat never closes itself.")
            return chatId
        }
        guard drivable(chat, client, id, takesAway: true) != nil else { return chatId }
        guard AgentReads.workspace(of: chat) != nil else {
            fail(client, id, .noWindow, "That chat has no window.")
            return chatId
        }
        let short = AgentReads.short(chatId)
        let close: @MainActor () -> Void = { @MainActor [weak self, weak client, weak chat] in
            guard let self, let client, let chat else { return }
            guard let window = AgentReads.workspace(of: chat) else { return self.fail(client, id, .noWindow, "That chat has no window.") }
            switch window.arsenalClose(chat, closesWindow: self.windowRefusal(window, client) == nil) {
            case .failure(let refusal): self.fail(client, id, .refused, refusal.message)
            case .success(let said): self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: said, short: short)))
            }
        }
        // Another device's chat with its Arsenal off: the owner's card first.
        if ownerFirst("close", chat, client, id, then: close) { close() }
        return chatId
    }

    // MARK: Windows

    /// Why this caller may not close `window` whole (the owner via Kore-main, for 0.3.12): never
    /// its own window or the last one; below Device only one all of whose tabs it opened (none
    /// the user's or another chat's, or no tabs at all), and never a box's. Nil: it may, once
    /// nothing in it would be lost (`Workspace.arsenalCloseWindow`). A last tab's close and archive
    /// take the window with it on the same rule.
    private func windowRefusal(_ window: Workspace, _ client: Client) -> (code: AgentCode, message: String)? {
        let own = callerChat(client)
        if let kept = window.arsenalWindowKept(caller: own) { return (.refused, kept) }
        let tier = tier(client)
        if tier >= .device { return nil }
        // Another device's window (a Mac one for a box chat): Device's, whatever it holds. No
        // window of its own to tell: refused.
        guard let own, let home = AgentReads.workspace(of: own) else { return (.noWindow, "This chat closed.") }
        if !Self.sameDevice(window.device, home.device) { return (.tier, AgentTools.otherDeviceLine(has: tier.rawValue)) }
        if window.boxFolder != nil {
            return (.tier, "A box's window needs Arsenal's \(AgentTools.tierName("device")) tier; this chat has \(AgentTools.tierName(tier.rawValue)). " + AgentTools.howLine)
        }
        guard window.arsenalOpenedAll(by: Workspace.openerKey(own)) else {
            return (.notOwn, "That window has tabs this chat didn't open: below \(AgentTools.tierName("device")), only a window all its own closes.")
        }
        return nil
    }

    /// `window.close`: a window named as `kore_list_chats` names it (its name, or its folder as
    /// listed, `device:path` for a box's), closed as its close button closes it once nothing in it
    /// would be lost (`windowRefusal` says who may). Logged with the window's folder.
    func closeWindow(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let ref = args.window?.trimmingCharacters(in: .whitespaces), !ref.isEmpty, ref.utf8.count <= 256 else {
            fail(client, id, .invalid, "Name the window: its name or its folder, as kore_list_chats shows it.")
            return nil
        }
        guard let own = callerChat(client), let home = AgentReads.workspace(of: own) else {
            fail(client, id, .noWindow, "This chat closed.")
            return nil
        }
        var seen = Set<ObjectIdentifier>()
        let found = (AgentReads.workspaces().filter { AgentReads.named($0, ref) } + Self.windows(named: ref, from: home))
            .filter { !$0.isClosed && seen.insert(ObjectIdentifier($0)).inserted }
        let folder = { (window: Workspace) in window.boxFolder ?? LinkSnapshot.homeRelative(window.folder.path) }
        // Another device's window: Device's, said before any folder is named.
        if tier(client) < .device, found.contains(where: { !Self.sameDevice($0.device, home.device) }) {
            fail(client, id, .tier, AgentTools.otherDeviceLine(has: tier(client).rawValue))
            return nil
        }
        guard let window = found.first else {
            fail(client, id, .noWindow, "No Kore window is called \(ref.prefix(64)).")
            return nil
        }
        guard found.count == 1 else {
            fail(client, id, .ambiguous, "Several windows go by that name: give its folder. " + found.map(folder).joined(separator: ", "))
            return nil
        }
        let target = folder(window)
        if let refusal = windowRefusal(window, client) {
            fail(client, id, refusal.code, refusal.message)
            return target
        }
        // D2: a box's window closes on the box, by the box's rules (a working chat there keeps it
        // open), then here.
        if let box = window.boxName {
            Task { @MainActor in
                switch await window.closeOnBox(force: false) {
                case .closed?: self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: own.id.uuidString, message: "Closed \(target) on \(box).")))
                case .asks?: self.fail(client, id, .refused, "A chat in that window is working on \(box): it stays open until that's done.")
                case .refused(let line)?: self.fail(client, id, .refused, line)
                case nil: self.fail(client, id, .noWindow, "That window closed.")
                }
            }
            return target
        }
        switch window.arsenalCloseWindow() {
        case .failure(let refusal): fail(client, id, .refused, refusal.message)
        case .success(let said): send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: own.id.uuidString, message: said)))
        }
        return target
    }

    // MARK: Archive

    /// `chat.archive` / `chat.unarchive` (the owner via Kore-main, 2026-12-01), by id only, never a
    /// title. Archive: an open chat's tab closes as kore_close closes it, then History archives it;
    /// a past chat (this chat's window's History) is archived there. Unarchive: back in History, not
    /// opened. Window: any chat in its window at or below its mode, the user's own too (this chat
    /// once its turn ends), and its window's History; Workspace: in any window. Another device's
    /// chat needs Device.
    func archiveChat(_ args: AgentArgs, _ client: Client, _ id: String, on: Bool) -> String? {
        guard let ref = args.chat?.trimmingCharacters(in: .whitespaces), !ref.isEmpty, ref.utf8.count <= 128 else {
            fail(client, id, .noChat, "Name the chat by its id: its short id (kore ls), its full id, or a past chat's (kore history).")
            return nil
        }
        guard let own = callerChat(client), let home = AgentReads.workspace(of: own) else {
            fail(client, id, .noWindow, "This chat closed.")
            return nil
        }
        if on {
            let chats = Dictionary(AgentReads.readable(own: client.chat).map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
            let named = { (ids: [String]) in ids.compactMap { chats[$0] }.map { "\(AgentReads.short($0.id.uuidString)) “\(AgentReads.title($0.title))”" }.joined(separator: ", ") }
            switch AgentRefs.resolveID(ref, chats: chats.values.map { (id: $0.id.uuidString, title: $0.title) }) {
            case .itself:
                return archiveOpen(own, own, client, id)
            case .chat(let found):
                guard let chat = chats[found] else { break }
                return archiveOpen(chat, own, client, id)
            case .byTitle(let ids):
                fail(client, id, .ambiguous, "Archive takes an id, never a title: " + named(ids))
                return nil
            case .ambiguous(let ids):
                fail(client, id, .ambiguous, "Several chats have that short id: give the full one. " + named(ids))
                return nil
            case .none:
                break
            }
        }
        // A past chat, by its History id.
        Task { @MainActor [weak self, weak client] in
            let found = await home.arsenalPast(ref)
            guard let self, let client, AgentChannel.current === self else { return }
            let session: SessionSummary
            switch found {
            case .failure(let refusal):
                return self.fail(client, id, .noChat, refusal.message)
            case .success(let summary):
                session = summary
            }
            if on, let chat = home.arsenalOpenChat(session: session.id) {
                _ = self.archiveOpen(chat, own, client, id)
                return
            }
            let result = on ? await home.arsenalArchive(past: session) : await home.arsenalUnarchive(session)
            guard AgentChannel.current === self else { return }
            switch result {
            case .failure(let refusal):
                self.fail(client, id, .refused, refusal.message)
            case .success(let said):
                if on { own.arsenalKeepArchived(session.id) } else { own.arsenalArchived.removeAll { $0 == session.id } }
                self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: session.id, message: said, short: Workspace.shortID(session.id))))
            }
        }
        return nil
    }

    /// An open chat archived: the caller's own once its turn ends, one it opened, any other it
    /// drives (no freer than it): in its window at Window, in any at Workspace.
    private func archiveOpen(_ chat: Chat, _ own: Chat, _ client: Client, _ id: String) -> String? {
        let chatId = chat.id.uuidString
        // Itself: an agent opened it (else it's the user's); another: this chat opened it.
        let opened = chat === own ? own.isHelper : chat.isHelper(of: Workspace.openerKey(own))
        // Another window's: Workspace's.
        if !opened, !inReach(chat, of: own, client) {
            fail(client, id, .tier, AgentTools.otherWindowLine(has: tier(client).rawValue))
            return chatId
        }
        if chat !== own, !opened, !chat.noFreer(than: own) {
            fail(client, id, .notOwn, chat.freerLine(than: own))
            return chatId
        }
        guard onDevice(chat, of: own, client, id) else { return chatId }
        guard let window = AgentReads.workspace(of: chat), let session = window.arsenalSession(of: chat) else {
            fail(client, id, .refused, Chat.archiveNothingLine)
            return chatId
        }
        let short = AgentReads.short(chatId)
        if chat === own {
            // Nothing is archived while it works: this turn ends first.
            own.arsenalArchiveAtEnd = true
            own.arsenalKeepArchived(session.id)
            send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: Chat.archiveAtEndLine, short: short)))
            return chatId
        }
        let archive: @MainActor () -> Void = { @MainActor [weak self, weak client] in
            guard let self, let client else { return }
            let closes = self.windowRefusal(window, client) == nil
            Task { @MainActor [weak self, weak client] in
                let result = await window.arsenalArchive(chat, closesWindow: closes)
                guard let self, let client, AgentChannel.current === self else { return }
                switch result {
                case .failure(let refusal):
                    self.fail(client, id, .refused, refusal.message)
                case .success(let said):
                    own.arsenalKeepArchived(session.id)
                    self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: said, short: short)))
                }
            }
        }
        // Another device's chat with its Arsenal off: the owner's card first.
        if ownerFirst("archive", chat, client, id, then: archive) { archive() }
        return chatId
    }

    /// A new chat in the caller's window, in front, at or below its mode; its first message, if given.
    /// A chat on a box opens it on that box, or with `place` `mac` in a window on this Mac; with
    /// `folder` (Device), in that folder's window. `silent`: the tab in front stays.
    func newChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let own = client.chat.flatMap({ AgentReads.chatsByID()[$0] }), let home = AgentReads.workspace(of: own) else {
            fail(client, id, .noWindow, "Only a chat in Kore opens chats, in its own window.")
            return nil
        }
        // A folder with place mac names one of the Mac's open windows (`macWindow`); alone, any
        // folder's window, opened if it must be (Device).
        if let folder = args.folder, args.place != "mac" { return newChat(in: folder, args, from: home, client, id) }
        let window: Workspace
        switch args.place {
        case nil, "box": window = home
        case "mac":
            // From a box: a chat on another device, Device's before anything else; a Mac chat
            // naming a folder: another window, Device's too. Either before any window is looked
            // up, so no refusal below Device names the Mac's folders.
            if home.device != nil, tier(client) < .device {
                fail(client, id, .tier, AgentTools.otherDeviceLine(has: tier(client).rawValue))
                return nil
            }
            if args.folder?.trimmingCharacters(in: .whitespaces).isEmpty == false, tier(client) < Self.folderTier {
                fail(client, id, .tier, AgentTools.folderTierLine(has: tier(client).rawValue))
                return nil
            }
            switch home.macWindow(folder: args.folder) {
            case .failure(let refusal):
                fail(client, id, .noWindow, refusal.message)
                return nil
            case .success(let mac):
                window = mac
            }
            // Another window than its own (a folder a Mac chat names): Device's, as a chat in
            // another folder is (`folderTier`).
            if window !== home, tier(client) < Self.folderTier {
                fail(client, id, .tier, AgentTools.folderTierLine(has: tier(client).rawValue))
                return nil
            }
        default:
            fail(client, id, .invalid, "place is box or mac.")
            return nil
        }
        guard roomForNew(client, id) else { return nil }
        if let text = args.text, text.utf8.count > Self.textMax {
            fail(client, id, .invalid, "A message can be \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        switch window.arsenalNewChat(provider: args.provider ?? own.provider.id, model: args.model, mode: args.mode, under: own, quiet: args.silent == true) {
        case .failure(let refusal):
            fail(client, id, .refused, refusal.message)
            return nil
        case .success(let chat):
            // Another window than its own (a box chat's on the Mac): where it went, so the caller can
            // say and find it. Its own: as the box alone says it.
            let lead = window === home ? "Opened a \(chat.provider.name) chat." : "Opened a \(chat.provider.name) chat in \(window.placeLine)."
            return made(chat, lead, args, client, id)
        }
    }

    /// A new chat's answer: counted, its first message sent, its short id back. A chat no open
    /// window of Kore's has (one made in a window Kore no longer lists) is refused, not answered
    /// with an id nothing finds. `early`: answered once the chat exists, its first message going
    /// once its CLI is up (`chat.wait` waits for it), not after the CLI's start.
    func made(_ chat: Chat, _ lead: String, _ args: AgentArgs, _ client: Client, _ id: String, early: Bool = false) -> String {
        let chatId = chat.id.uuidString
        guard AgentReads.workspace(of: chat) != nil else {
            log("arsenal-new-unlisted", client, ["caller": client.callerClass, "chat": client.chat, "target": chatId])
            fail(client, id, .noWindow, "Kore made the chat, but its window isn't one Kore lists as open: ask again in a moment.")
            return chatId
        }
        spentNew(chat, client)
        let message = lead + placed(chat, opened: true, args, client)
        // Its first message: answered once its CLI has it, or with why not (a box that won't
        // start it), never "Sent." before it went.
        if let text = args.text, !text.isEmpty {
            delivered(chat, text, lead: message + " ", spend: false, opened: true, early: early, reportTo: reportTo(args, client), client, id)
            return chatId
        }
        send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: message, short: AgentReads.short(chatId))))
        return chatId
    }

    /// A tab an agent opened (`opened`; else one that was open already): its opener and the turn
    /// it was opened in kept with it; placed where `to` says, or beside the caller
    /// (`Workspace.arsenalSettle`); then in the group it named (`group`). What its answer adds.
    func placed(_ chat: Chat, opened: Bool, _ args: AgentArgs, _ client: Client) -> String {
        guard let own = callerChat(client), let window = AgentReads.workspace(of: chat) else { return "" }
        var said = ""
        if opened, own !== chat {
            chat.opener = ArsenalOpener(by: Workspace.openerKey(own), turn: own.arsenalTurn)
            if let refusal = window.arsenalSettle(chat, to: args.to, by: own) { said += " " + refusal }
        } else if args.to != nil {
            said += " It was open: it stays where it is (kore_arrange moves it)."
        }
        guard let group = args.group else { return said }
        switch window.arsenalJoin(chat, group: group, by: own, front: args.silent != true) {
        case .success(let line): return said + " " + line
        case .failure(let refusal): return said + " " + refusal.message
        }
    }

    /// The caller's window's tabs and groups arranged (`Workspace.arsenalArrange`): layout only,
    /// in its own window; a tab another window has is refused with that reason.
    func arrangeTabs(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let own = callerChat(client), let home = AgentReads.workspace(of: own) else {
            fail(client, id, .noWindow, "Only a chat in Kore arranges tabs, in its own window.")
            return nil
        }
        let tabs = args.tabs ?? []
        guard tabs.allSatisfy({ $0.utf8.count <= 64 }), [args.group, args.to, args.name].allSatisfy({ ($0 ?? "").utf8.count <= 256 }) else {
            fail(client, id, .invalid, "Tab ids, group names and places are short.")
            return own.id.uuidString
        }
        let ask = ArsenalArrange(
            tabs: tabs, group: args.group, to: args.to, fold: args.fold, name: args.name, ungroup: args.ungroup ?? false, show: args.show ?? false,
            asked: args.asked ?? false)
        let others = AgentReads.workspaces().filter { $0 !== home }
        done(home.arsenalArrange(ask, by: own, elsewhere: { ref in others.contains { $0.arsenalTab(ref) != nil } }), own, client, id)
        return own.id.uuidString
    }

    /// The lowest tier that opens a chat in another folder's window (the owner, 2026-11-22).
    static let folderTier = AgentTier.device

    /// `chat.new` with `folder`: that folder's window (a path on the caller's device, or
    /// `device:path` on a connected box Kore has), opened when none is, quietly with `silent`;
    /// the chat as `arsenalNewChat` makes one, under the same limits.
    func newChat(in folder: String, _ args: AgentArgs, from home: Workspace, _ client: Client, _ id: String) -> String? {
        let has = tier(client)
        guard has >= Self.folderTier else {
            fail(client, id, .tier, AgentTools.folderTierLine(has: has.rawValue))
            return nil
        }
        guard args.place == nil else {
            fail(client, id, .invalid, "Give folder or place, not both.")
            return nil
        }
        guard !folder.trimmingCharacters(in: .whitespaces).isEmpty, folder.utf8.count <= 4096 else {
            fail(client, id, .invalid, "Name the folder: a path, or device:path.")
            return nil
        }
        guard roomForNew(client, id) else { return nil }
        if let text = args.text, text.utf8.count > Self.textMax {
            fail(client, id, .invalid, "A message can be \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        let quiet = args.silent == true
        let clock = ContinuousClock()
        let start = clock.now
        // The caller held until it's answered: a chat made after it went is still made and kept,
        // and the outcome logged either way (`agent-cmd-done`).
        Task { @MainActor [weak self] in
            var times = ArsenalWindows.Times()
            let found = await ArsenalWindows.window(folder, from: home, quiet: quiet, times: &times)
            guard let self else { return }
            let gone = AgentChannel.current !== self || self.clients[client.token] == nil
            let chatStart = clock.now
            self.lastResult = "ok"
            var made: Chat?
            switch found {
            case .failure(let refusal):
                self.fail(client, id, .noWindow, refusal.message)
            case .success(let found):
                made = self.newChat(in: found.window, opened: found.opened, args, from: home, client, id)
            }
            let ms = { (d: Duration?) in d.map { String(Int(($0 / .milliseconds(1)).rounded())) } }
            let windowResult = switch found {
            case .failure: "failed"
            case .success(let found): found.opened ? "opened" : "found"
            }
            self.log("arsenal-window", client, [
                "kind": times.box ? "box" : "mac", "result": windowResult, "dial_ms": ms(times.dial), "window_ms": ms(times.window),
                "chat_ms": made == nil ? nil : ms(clock.now - chatStart),
            ])
            self.log("agent-cmd-done", client, [
                "caller": client.callerClass, "chat": client.chat, "cmd": AgentCommand.new.name, "target": made?.id.uuidString,
                "result": gone ? "caller-gone" : self.lastResult, "ms": ms(clock.now - start),
            ])
        }
        // Its log line names no chat and says no outcome: neither is known yet.
        lastResult = "pending"
        return nil
    }

    /// `chat.new` with `folder`, once its window is found or opened: the chat made there, under the
    /// caller's access and limits as they are now; nil when it wasn't (the caller told why).
    func newChat(in window: Workspace, opened: Bool, _ args: AgentArgs, from home: Workspace, _ client: Client, _ id: String) -> Chat? {
        let quiet = args.silent == true
        // Its access and the limits again, after the wait for the window.
        guard AgentChannel.current === self, tier(client) >= Self.folderTier else {
            fail(client, id, .tier, AgentTools.folderTierLine(has: tier(client).rawValue))
            return nil
        }
        guard let own = callerChat(client) else {
            fail(client, id, .noWindow, "The chat that asked for it closed.")
            return nil
        }
        guard roomForNew(client, id) else { return nil }
        switch window.arsenalNewChat(provider: args.provider ?? own.provider.id, model: args.model, mode: args.mode, under: own, quiet: quiet) {
        case .failure(let refusal):
            fail(client, id, .refused, refusal.message)
            return nil
        case .success(let chat):
            // A window open already comes to the front, as its chat does; a quiet one stays.
            if !quiet, !opened, window !== home { ArsenalWindows.front(window) }
            let lead = "Opened a \(chat.provider.name) chat in \(window.windowName) (\(Self.startsWith(chat)))."
            _ = made(chat, lead, args, client, id, early: true)
            return chat
        }
    }

    /// The model and mode a chat it opened starts in, for its answer: "model haiku, mode Auto".
    static func startsWith(_ chat: Chat) -> String {
        let model = chat.controls.currentModel?.name ?? chat.launchModel ?? "\(chat.provider.name)'s default"
        let mode = chat.provider.modes.first { $0.id == chat.controls.mode }?.label ?? chat.controls.mode
        return "model \(model), mode \(mode)"
    }

    /// Room for a chat it makes: fewer than `madeOpen` of them open, and `newPerHour` not spent.
    /// Only a chat that opens spends it (`spentNew`).
    func roomForNew(_ client: Client, _ id: String) -> Bool {
        let open = AgentReads.chatsByID()
        let mine = made[client.key]?.allObjects.filter { open[$0.id.uuidString] != nil } ?? []
        guard mine.count < Self.madeOpen else {
            fail(client, id, .limit, "\(Self.madeOpen) chats this one opened are open: close one first.")
            return false
        }
        if let free = newBudgets[client.key, default: RateLimiter(limit: Self.newPerHour, per: 3600)].nextFree() {
            fail(client, id, .limit, "\(Self.newPerHour) new chats an hour at most: " + Self.freesUp(free))
            return false
        }
        return true
    }

    func spentNew(_ chat: Chat, _ client: Client) {
        // Made by this chat (and so by whatever made it): it never allows commands there.
        if let own = callerChat(client), own !== chat { chat.arsenalOrigins = Chat.origins(madeBy: own) }
        _ = newBudgets[client.key, default: RateLimiter(limit: Self.newPerHour, per: 3600)].take()
        let mine = made[client.key, default: .weakObjects()]
        made[client.key] = mine
        mine.add(chat)
    }

    /// When the next one frees up, for a limit's refusal.
    static func freesUp(_ date: Date, now: Date = Date()) -> String { ArsenalRules.freesUp(date, now: now) }

    /// A fork of a chat it reaches (its own included), opened as the fork in a message's menu opens
    /// one: in front, the conversation with it, in that chat's mode, Arsenal off. A new chat for the
    /// limits. Where it starts is the CLI's to say, so it answers when the tab is open.
    func forkChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let chat = changeable(args, client, id) else { return nil }
        guard AgentReads.workspace(of: chat) != nil else {
            fail(client, id, .noChat, "That chat has no window of its own (it's on a board).")
            return chat.id.uuidString
        }
        guard roomForNew(client, id) else { return chat.id.uuidString }
        if let text = args.text, text.utf8.count > Self.textMax {
            fail(client, id, .invalid, "A message can be \(Self.textMax / 1024) KiB at most.")
            return chat.id.uuidString
        }
        let at = args.at.map { String($0.prefix(4096)) }
        // Into the other CLI: the whole conversation, carried as Import carries it.
        let across = args.provider.flatMap { $0 == chat.provider.id ? nil : $0 }
        if across != nil, at != nil {
            fail(client, id, .invalid, "A fork into another CLI carries the whole conversation: leave out at.")
            return chat.id.uuidString
        }
        let message = args.text.flatMap { $0.isEmpty ? nil : $0 }
        Task { @MainActor [weak self, weak client] in
            let start = across == nil ? await chat.arsenalForkStart(at: at) : nil
            // Its access, its reach and the limits again, after the wait for the CLI.
            guard let self, let client, AgentChannel.current === self, self.tier(client) >= .own else { return }
            guard let own = client.chat.flatMap({ AgentReads.chatsByID()[$0] }), chat === own || chat.noFreer(than: own),
                let window = AgentReads.workspace(of: chat)
            else {
                let own = client.chat.flatMap { AgentReads.chatsByID()[$0] }
                return self.fail(client, id, .notOwn, own.map { chat.freerLine(than: $0) } ?? Chat.freerLine(always: false))
            }
            // Its device too: a tier lowered from Device while the CLI started forks nothing there.
            guard self.onDevice(chat, of: own, client, id) else { return }
            guard self.roomForNew(client, id) else { return }
            let opened: Result<Chat, ArsenalRefusal>
            if let across {
                opened = await window.arsenalForkAcross(chat, to: across, model: args.model, under: own)
                guard AgentChannel.current === self, self.tier(client) >= .own, self.onDevice(chat, of: own, client, id) else { return }
            } else {
                switch start {
                case .failure(let refusal): opened = .failure(refusal)
                case .success(let (start, draft)):
                    opened = window.arsenalOpenFork(chat, start, draft: draft, model: args.model, message: message != nil)
                case nil: return
                }
            }
            switch opened {
            case .failure(let refusal):
                self.fail(client, id, .refused, refusal.message)
            case .success(let fork):
                self.spentNew(fork, client)
                var said = (across == nil ? "Forked it." : "Forked it into \(fork.provider.name).") + self.placed(fork, opened: true, args, client)
                if let message {
                    let sent = self.ruled(message, to: fork, client)
                    switch fork.arsenalSend(sent, from: self.callerName(client), sender: self.callerSender(client), reportTo: self.reportTo(args, client)) {
                    case .success: said += " Sent."
                    case .failure(let refusal): said += " " + refusal.message
                    }
                }
                let forkId = fork.id.uuidString
                self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: forkId, message: said, short: AgentReads.short(forkId))))
            }
        }
        return chat.id.uuidString
    }

    // MARK: Waiting

    /// Until the chat's turn ends or a card asks (or `timeout`, 300 s at most): its state and last
    /// answer. Held by the follow taps, so nothing polls; only the command counts toward the limit.
    func wait(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        if let ask = args.ask { return waitAsk(ask, args, client, id) }
        guard let chat = resolve(args.chat, client, id) else { return nil }
        let chatId = chat.id.uuidString
        guard chatId != client.chat else {
            fail(client, id, .refused, "Not this chat: its turn is the one asking.")
            return chatId
        }
        guard AgentReads.state(chat) == "working" else {
            waited(client, id, chat, timedOut: false)
            return chatId
        }
        guard client.waits[chatId] == nil else {
            fail(client, id, .refused, "Already waiting on that chat.")
            return chatId
        }
        let wait = Client.Wait(id: id)
        client.waits[chatId] = wait
        followsChanged()
        let seconds = min(max(args.timeout ?? Self.waitMax, 1), Self.waitMax)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self, weak client] in
            MainActor.assumeIsolated {
                guard let self, let client, client.waits[chatId]?.token == wait.token else { return }
                client.waits[chatId] = nil
                if let chat = AgentReads.chatsByID()[chatId] {
                    self.waited(client, id, chat, timedOut: true)
                } else {
                    self.fail(client, id, .noChat, "That chat closed.")
                }
                self.followsChanged()
            }
        }
        return chatId
    }

    func waited(_ client: Client, _ id: String, _ chat: Chat, timedOut: Bool) {
        let answer = chat.transcript.entries.last { $0.kind == .answer }.flatMap { AgentReads.row($0, folder: chat.folder).text }
        send(client, AgentResult(id: id, ok: true, data: AgentWaited(
            chat: chat.id.uuidString, state: AgentReads.state(chat), answer: answer, cards: AgentReads.cards(chat).count, timedOut: timedOut)))
    }

    /// Waits on a chat no longer there, or no longer readable: answered so.
    func endWaits(_ client: Client, keeping readable: Set<String>) {
        for (chatId, wait) in client.waits where !readable.contains(chatId) {
            fail(client, wait.id, .noChat, "That chat closed, or can't be read now.")
            client.waits[chatId] = nil
        }
    }

    /// A past chat opened as History opens it (`Workspace.arsenalOpen`), in its folder's window, in
    /// front: a new chat for the limits when it wasn't open already.
    func openChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let session = args.session, !session.isEmpty, session.utf8.count <= 128 else {
            fail(client, id, .invalid, "Name the past chat: its session id, as kore history shows it.")
            return nil
        }
        guard let own = client.chat.flatMap({ AgentReads.chatsByID()[$0] }), let window = window(args, client, id) else { return nil }
        // A past chat opened on another device: Device's. No window of its own: refused.
        guard let home = AgentReads.workspace(of: own) else {
            fail(client, id, .noWindow, "Only a chat in Kore opens chats.")
            return nil
        }
        guard onDevice(window, from: home, client, id) else { return nil }
        guard roomForNew(client, id) else { return nil }
        // A box window's opens over the link: answered when the box has it.
        Task { @MainActor [weak self, weak client] in
            let result = await window.arsenalOpen(session: session, under: own, quiet: args.silent == true)
            guard let self, let client, AgentChannel.current === self else { return }
            // Its device again after the wait: a tier lowered from Device meanwhile gets no chat there.
            guard self.onDevice(window, from: home, client, id) else { return }
            switch result {
            case .failure(let refusal):
                self.fail(client, id, .refused, refusal.message)
            case .success(let (chat, opened)):
                if opened { self.spentNew(chat, client) }
                let chatId = chat.id.uuidString
                let message = (opened ? "Opened “\(AgentReads.title(chat.title))”." : args.silent == true ? "It was open." : "It was open: in front.") + self.placed(chat, opened: opened, args, client)
                self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: message, short: AgentReads.short(chatId))))
            }
        }
        // Its log line names no chat: the one it opens isn't known yet.
        return nil
    }
}
