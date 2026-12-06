import AgentTools
import Foundation
import KoreCore
import LinkProtocol
import src

// A box's Arsenal for the box's own History and windows (the owner, 2026-12-07: kore-host
// "exactly like kore in its background"): a box chat opens, wakes, forks, archives and puts back
// the box's own past chats, and closes the box's windows, by the Mac's rules and in its words
// (`AgentChannel.openChat`, `wake`, `forkChat`, `archiveChat`, `closeWindow`), a Mac linked or
// not (`answersHere`). Each call is judged by the calling chat's own tier and mode, never by a
// link's grant: a link's handler (`historyOp`) is reached only once these rules passed, and only
// for what it does the same for both (an open, an archive flag).

extension HostArsenal {
    /// A past chat being opened by a call, so a second call for it waits for that one.
    typealias Opening = Task<(hc: HostChat, opened: Bool)?, Never>
}

extension HostDaemon {
    // MARK: Open

    /// `chat.open`: a past chat of the caller's folder's History (another the box serves at
    /// Workspace), opened on the box as History opens it, its mode no freer than the caller's,
    /// its Arsenal off. A new chat for the limits when it wasn't open.
    func openPast(_ hc: HostChat, _ args: AgentArgs) async -> Data {
        guard let session = args.session?.trimmingCharacters(in: .whitespaces), !session.isEmpty, session.utf8.count <= 128 else {
            return Self.failed(.invalid, "Name the past chat: its session id, as kore history shows it.")
        }
        var folder = hc.record.folder
        if let named = args.folder {
            // Another device's folder: its History is there.
            guard let found = historyFolder(named, of: hc) else { return Self.failed(.noWindow, Self.notConnected) }
            if Self.standard(found) != Self.standard(folder) {
                guard tier(hc) >= .drive else { return Self.failed(.noWindow, "Past chats can be read only for this chat's own folder: other folders need Workspace.") }
                folder = found
            }
        }
        if let refused = roomForNew(hc) { return refused }
        let past = await history(windowId: Self.windowID(folder), query: nil, archived: false)
        let wanted = session.lowercased()
        let found = ShortID.matches(wanted, in: past.map(\.id)).compactMap { id in past.first { $0.id == id } }
        guard let summary = found.first(where: { $0.id.lowercased() == wanted }) ?? (found.count == 1 ? found.first : nil) else {
            if found.isEmpty, let archived = archivedHere(wanted, in: folder) { return Self.failed(.refused, Self.archivedLine(archived)) }
            let ids = past.map(\.id)
            let named = found.map { "\(AgentRefs.short($0.id, among: ids)) \u{201C}\(Self.title($0.title))\u{201D}" }.joined(separator: ", ")
            let name = URL(fileURLWithPath: folder).lastPathComponent
            return Self.failed(.refused, found.isEmpty ? "No past chat in \(name) has that id." : "Several past chats match that id: \(named). Name one by its id.")
        }
        switch await openSession(summary, folder: folder, under: hc) {
        case .failure(let refused): return refused.line
        case .success(let (target, opened)):
            let message = opened ? "Opened \u{201C}\(Self.title(target.title))\u{201D}." : "It was open."
            return Self.ok(AgentDone(chat: target.id, message: message, short: AgentRefs.short(target.id)))
        }
    }

    /// The past chat open on the box, as History opens it: its box chat back, or its CLI's session
    /// resumed in a new one. Opened by this call: no freer than the caller from its first start,
    /// its Arsenal off, the caller's helper, and spent from the caller's new chats. One call opens
    /// it however many ask at once; the rest have it as open.
    func openSession(_ summary: HistorySession, folder: String, under hc: HostChat) async -> Result<(hc: HostChat, opened: Bool), Refused> {
        if let open = chats.first(where: { $0.id == summary.id || $0.record.session == summary.id }) { return .success((open, false)) }
        let key = folder + "\n" + summary.id
        if let underway = boxArsenal.opening[key] {
            guard let done = await underway.value else { return .failure(Refused(Self.failed(.refused, "Kore couldn't open that chat."))) }
            return .success((done.hc, false))
        }
        if let refused = openRefusal(summary, under: hc) { return .failure(refused) }
        guard let provider = Registry.provider(summary.provider) else { return .failure(Refused(Self.failed(.refused, "Kore runs claude or codex."))) }
        let rank = rank(hc)
        // No freer than the caller, and never above what a box chat goes to from Arsenal (Auto).
        let capped = provider.modes.filter { $0.listed || $0.id == CodexModes.readOnly }.filter {
            Chat.noFreer($0.id, unreviewed: false, than: rank.id, unreviewed: rank.unreviewed) && LinkPolicy.cappedMode($0.id, provider: provider.id) == $0.id
        }
        guard let highest = capped.max(by: { Chat.modeLevel($0.id) < Chat.modeLevel($1.id) }) else {
            let label = hc.chat?.controls.activeMode.label ?? hc.provider.modes.first { $0.id == rank.id }?.label ?? rank.id
            return .failure(Refused(Self.failed(.refused, "Only you can open a \(provider.name) chat from this one: its lowest mode does more on its own than \(label).")))
        }
        let ceiling = min(max(capped.map(\.level).max() ?? 1, 1), LinkPolicy.raiseCap.rawValue)
        let opening: HostArsenal.Opening = Task { @MainActor [weak self] in
            guard let self else { return nil }
            // Opened meanwhile (a client's History, another call): that chat, not a second one.
            if let open = self.chats.first(where: { $0.id == summary.id || $0.record.session == summary.id }) { return (open, false) }
            let args = ControlArgs(windowId: Self.windowID(folder), provider: summary.provider, sessionId: summary.id, settings: ChatSettings(modeCeiling: ceiling))
            let result = await withCheckedContinuation { (done: CheckedContinuation<LinkMessage.Result, Never>) in
                if let now = self.historyOp(.historyOpen, args, id: "box", reply: { done.resume(returning: $0) }) { done.resume(returning: now) }
            }
            guard result.ok, let made = result.chatId.flatMap(self.chat) else { return nil }
            return (made, true)
        }
        boxArsenal.opening[key] = opening
        let done = await opening.value
        boxArsenal.opening[key] = nil
        guard let (made, opened) = done else { return .failure(Refused(Self.failed(.refused, "Kore couldn't open that chat."))) }
        guard opened else { return .success((made, false)) }
        // As the Mac's open: its Arsenal is the user's to give back, its mode no freer than the caller's.
        arsenalSaid(nil, made)
        lower(made, to: highest.id, under: hc)
        spentNew(made, by: hc)
        broadcast(chats: [made])
        return .success((made, true))
    }

    /// Why a box chat may not open this past chat, before anything starts: one that runs on
    /// another device now, an archived one (put back first), or one kept in a mode freer than the
    /// caller's that isn't its own helper (only the owner opens that; it isn't lowered quietly).
    func openRefusal(_ summary: HistorySession, under hc: HostChat) -> Refused? {
        if summary.archived { return Refused(Self.failed(.refused, "It's archived: kore unarchive \(AgentRefs.short(summary.id)) puts it back first.")) }
        guard let kept = closedChats.first(where: { $0.id == summary.id || $0.record.session == summary.id }) else { return nil }
        if !kept.ownedHere { return Refused(Self.failed(.refused, "That chat runs on another device now: open it there.")) }
        if kept.record.archived == true { return Refused(Self.failed(.refused, "It's archived: kore unarchive \(AgentRefs.short(kept.id)) puts it back first.")) }
        if !kept.isHelper(of: hc.id), !noFreer(kept, than: hc) { return Refused(Self.failed(.notOwn, Chat.freerLine(always: false))) }
        return nil
    }

    /// A closed chat of the folder's that's archived, which `ref` names by its id: never opened
    /// from Arsenal until it's put back.
    func archivedHere(_ ref: String, in folder: String) -> HostChat? {
        closedChats.first { $0.record.archived == true && Self.standard($0.record.folder) == Self.standard(folder) && ShortID.names(ref, $0.id) }
    }

    static func archivedLine(_ hc: HostChat) -> String { "It's archived: kore unarchive \(AgentRefs.short(hc.id)) puts it back first." }

    /// What a close of the chat would lose: its live chat's, and a sleeping one's kept draft.
    static func closeHold(_ hc: HostChat) -> ArsenalCloseHold {
        var hold = hc.chat?.arsenalCloseHold ?? ArsenalCloseHold()
        if !(hc.record.draft ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { hold.draft = true }
        return hold
    }

    /// A chat a caller opened, put in `mode` when it would do more on its own than the caller.
    func lower(_ made: HostChat, to mode: String, under hc: HostChat) {
        guard !noFreer(made, than: hc) else { return }
        if let chat = made.chat { chat.setMode(mode, remember: false, raises: false) } else { made.setMode(mode) }
    }

    /// A chat this one opened (a new one, a past one, a fork): its helper, made by it, against its limits.
    func spentNew(_ made: HostChat, by hc: HostChat) {
        guard made !== hc else { return }
        _ = boxArsenal.news[hc.id, default: RateLimiter(limit: ArsenalRules.newPerHour, per: 3600)].take()
        boxArsenal.made[hc.id, default: []].append(made.id)
        made.arsenalOrigins = [hc.id] + hc.arsenalOrigins.filter { $0 != hc.id }
        made.setOpener(ArsenalOpener(by: hc.id, turn: hc.chat?.arsenalTurn))
    }

    // MARK: Wake

    /// `chat.send` to a chat that isn't open: by its CLI session id among the open ones, else a
    /// past chat of the caller's folder's History, opened as `chat.open` opens it and then sent the
    /// message (`AgentChannel.wake`'s rules and words). Only the caller's own folder wakes one:
    /// opened, its Arsenal is off, so another folder's would be out of reach.
    func wake(_ ref: String, _ hc: HostChat, _ args: AgentArgs, in folder: String?) async -> Data {
        let quoted = "\u{201C}\(ref.prefix(80))\u{201D}"
        let window = folder ?? hc.record.folder
        let place = Self.shownFolder(window)
        let wanted = ref.trimmingCharacters(in: .whitespaces).lowercased()
        let bySession = readable(hc, in: folder).filter { chat in chat.record.session.map { ShortID.names(wanted, $0.lowercased()) } ?? false }
        if bySession.count == 1 { return sendOpen(bySession[0], hc, args.text, when: args.when) }
        if bySession.count > 1 {
            let names = bySession.map { "\(AgentRefs.short($0.id)) \u{201C}\(Self.title($0.title))\u{201D}" }
            return Self.failed(.ambiguous, "Several open chats' sessions start with \(quoted): " + names.joined(separator: ", ") + ".")
        }
        guard let text = args.text, text.utf8.count <= ArsenalRules.textMax else {
            return Self.failed(.invalid, "Say the message, \(ArsenalRules.textMax / 1024) KiB at most.")
        }
        if let refusal = Chat.arsenalRefusal(text) { return Self.failed(.refused, refusal.message) }
        if Chat.arsenalLead(text) == "/" {
            return Self.failed(.refused, "\(quoted) isn't open, and a \u{201C}/\u{201D} command goes only to an open chat, whose list has it: open it first (kore open).")
        }
        if let free = boxArsenal.sends[hc.id, default: RateLimiter(limit: ArsenalRules.sendsPerMinute, per: 60)].nextFree() {
            return Self.failed(.limit, "\(ArsenalRules.sendsPerMinute) messages a minute at most: " + ArsenalRules.freesUp(free))
        }
        if let refused = roomForNew(hc) { return refused }
        let past = await history(windowId: Self.windowID(window), query: nil, archived: false)
        let summary: HistorySession
        switch AgentRefs.resolvePast(ref, sessions: past.map { (id: $0.id, title: $0.title, archived: $0.archived) }) {
        case .none:
            if let archived = archivedHere(wanted, in: window) { return Self.failed(.refused, Self.archivedLine(archived)) }
            return Self.failed(.noChat, "No open or past chat matches \(quoted) in \(place).")
        case .ambiguous(let ids):
            let all = past.map(\.id)
            let names = ids.compactMap { id in past.first { $0.id == id } }.map { "\(AgentRefs.short($0.id, among: all)) \u{201C}\(Self.title($0.title))\u{201D}" }
            return Self.failed(.ambiguous, "Several past chats match \(quoted): " + names.joined(separator: ", ") + ". Name one by its id; nothing was sent.")
        case .session(let id):
            guard let found = past.first(where: { $0.id == id }) else { return Self.failed(.noChat, "No open or past chat matches \(quoted) in \(place).") }
            summary = found
        }
        guard Self.standard(window) == Self.standard(hc.record.folder) else {
            return Self.failed(
                .notOwn,
                "\u{201C}\(Self.title(summary.title))\u{201D} is in History in \(place), another folder: opened from here its Arsenal is off, so this chat couldn't reach it. Nothing was opened or sent.")
        }
        switch await openSession(summary, folder: window, under: hc) {
        case .failure(let refused): return refused.line
        case .success(let (target, opened)):
            let lead = opened ? "Opened \u{201C}\(Self.title(target.title))\u{201D}. " : ""
            // Opened, it must be one this caller reads and drives, as `chat.send` would find it.
            guard readable(hc).contains(where: { $0 === target }) else { return Self.failed(.notOwn, lead + "This chat can't reach it now: not sent.") }
            let line = sendOpen(target, hc, text, when: args.when)
            guard opened else { return line }
            return Self.led(lead, line, short: AgentRefs.short(target.id))
        }
    }

    /// The answer with `lead` in front of its message (a failure's too), and the chat's short id.
    static func led(_ lead: String, _ line: Data, short: String) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return line }
        if var data = object["data"] as? [String: Any] {
            data["message"] = lead + (data["message"] as? String ?? "")
            data["short"] = short
            object["data"] = data
        } else if let message = object["message"] as? String {
            object["message"] = lead + message
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? line
    }

    // MARK: Fork

    /// `chat.fork`: a chat it reaches (its own included) forked into a new chat in the same folder,
    /// as a message's Fork makes one (`AgentChannel.forkChat`): before a user message `at` names
    /// (-N from the end, its row id or its text), else after the last answer; in that chat's mode,
    /// its Arsenal off, and sent `text` if given. A new chat for the limits. Into the other CLI is
    /// the Mac's (its import).
    func forkChat(_ hc: HostChat, _ args: AgentArgs) async -> Data {
        var picked: HostChat?
        let reached = changeable(args.chat, hc) { target in
            picked = target
            return Data()
        }
        guard let target = picked else { return reached }
        if let refused = roomForNew(hc) { return refused }
        if let text = args.text, text.utf8.count > ArsenalRules.textMax {
            return Self.failed(.invalid, "A message can be \(ArsenalRules.textMax / 1024) KiB at most.")
        }
        if let other = args.provider, other != target.record.provider {
            return Self.failed(.noWindow, "A fork into another CLI is made by Kore on a Mac. " + Self.notConnected)
        }
        var launch: String?
        if let model = args.model {
            let known = clis.first { $0.provider == target.record.provider }?.models.map {
                ModelOption(id: $0.id, name: $0.name, resolved: $0.id, efforts: $0.efforts)
            } ?? []
            guard !known.isEmpty else { return Self.failed(.refused, "\(target.provider.name) here hasn't listed its models yet: fork without a model.") }
            switch ArsenalModels.find(model, in: known, cli: target.provider.name) {
            case .success(let option): launch = option.id
            case .failure(let refusal): return Self.failed(.refused, refusal.message)
            }
        }
        if let held = Self.held(target) { return Self.failed(.refused, held.message) }
        guard let chat = live(target) else { return Self.failed(.refused, "Too many CLIs are running on this box.") }
        await chat.startOnce()
        guard chat.sessionId != nil else { return Self.failed(.refused, "This chat can't be forked yet.") }
        let start: ForkStart
        var draft = ""
        switch Self.forkPoint(args.at.map { String($0.prefix(4096)) }, in: chat.transcriptView.entries) {
        case .failure(let refusal): return Self.failed(.refused, refusal.message)
        case .success(let (entry, after)):
            guard let found = after ? await chat.forkStart(after: entry) : await chat.forkStart(entry) else {
                return Self.failed(.refused, "Couldn't fork it: the chat says why.")
            }
            start = found
            if !after, entry.kind == .user { draft = entry.text }
        }
        // Its reach and the limits again, after the wait for the CLI.
        guard chats.contains(where: { $0 === hc }), tier(hc) >= .own, target === hc || noFreer(target, than: hc) else {
            return Self.failed(.notOwn, Chat.freerLine(always: false))
        }
        if let refused = roomForNew(hc) { return refused }
        let message = args.text.flatMap { $0.isEmpty ? nil : $0 }
        guard let made = forked(target, chat, start, draft: message == nil ? draft : "", arsenal: false, fullAccess: false) else {
            return Self.failed(.noWindow, "That folder isn't on this box.")
        }
        if let launch { made.setModel(launch) }
        // Its Arsenal off and its mode the source's, capped at Auto: never freer than the caller.
        let rank = rank(hc)
        if let lowest = made.provider.modes.filter({ $0.listed || $0.id == CodexModes.readOnly })
            .filter({ Chat.noFreer($0.id, unreviewed: false, than: rank.id, unreviewed: rank.unreviewed) && LinkPolicy.cappedMode($0.id, provider: made.record.provider) == $0.id })
            .max(by: { Chat.modeLevel($0.id) < Chat.modeLevel($1.id) })
        {
            lower(made, to: lowest.id, under: hc)
        }
        spentNew(made, by: hc)
        var said = "Forked it."
        if let message {
            if let fork = live(made) {
                switch fork.arsenalSend(made.isHelper(of: hc.id) ? HelperRule.applied(message) : message, from: callerName(hc)) {
                case .success: said += " Sent."
                case .failure(let refusal): said += " " + refusal.message
                }
                armIdle(made)
            } else {
                said += " Too many CLIs are running on this box."
            }
        }
        broadcast(chats: [made])
        return Self.ok(AgentDone(chat: made.id, message: said, short: AgentRefs.short(made.id)))
    }

    /// Where an agent's fork starts, as the Mac finds it (`Chat.arsenalForkStart`): the user message
    /// `ref` names (-N from the end, its row id, its text, or a part only it has), or with none the
    /// last answer, forked after.
    static func forkPoint(_ ref: String?, in entries: [TranscriptLog.Entry]) -> Result<(entry: TranscriptLog.Entry, after: Bool), ArsenalRefusal> {
        guard let ref, !ref.trimmingCharacters(in: .whitespaces).isEmpty else {
            guard let last = entries.last(where: { $0.kind == .answer }) else { return .failure(.init("Nothing to fork yet: it hasn't answered.")) }
            return .success((last, true))
        }
        let messages = entries.filter { ($0.kind == .user || $0.kind == .peer) && !$0.inTurn && $0.isTurnMessage }
        if let back = Self.fromEnd(ref) {
            guard back <= messages.count else {
                return .failure(.init(messages.isEmpty ? "It has no messages to fork at yet." : "It has \(messages.count) message(s): -1 to -\(messages.count)."))
            }
            return .success((messages[messages.count - back], false))
        }
        let wanted = ref.lowercased()
        let found = messages.first { $0.id.uuidString.lowercased() == wanted || $0.text.lowercased() == wanted }
            ?? { let parts = messages.filter { $0.text.lowercased().contains(wanted) }; return parts.count == 1 ? parts[0] : nil }()
        guard let entry = found else { return .failure(.init("No one message matches \u{201C}\(ref.prefix(80))\u{201D}: give its row id (kore log), or more of its text.")) }
        return .success((entry, false))
    }

    /// "-3" → 3; nil for anything else (`Chat.fromEnd` on the Mac).
    static func fromEnd(_ ref: String) -> Int? {
        let ref = ref.trimmingCharacters(in: .whitespaces)
        guard ref.hasPrefix("-"), let n = Int(ref.dropFirst()), n > 0 else { return nil }
        return n
    }

    // MARK: Archive and back

    /// `chat.archive` of a past chat, and `chat.unarchive`: a chat in the caller's folder's History,
    /// by its id only (`AgentChannel.archiveChat`'s words). Put back, it isn't opened.
    func archivePast(_ hc: HostChat, _ ref: String, on: Bool) async -> Data {
        let folder = hc.record.folder
        let windowId = Self.windowID(folder)
        let wanted = ref.trimmingCharacters(in: .whitespaces).lowercased()
        var listed = await history(windowId: windowId, query: nil, archived: !on)
        var found = ShortID.matches(wanted, in: listed.map(\.id))
        // Not in the list it would be in: the other one says why (archived already, or not).
        if found.isEmpty {
            listed = await history(windowId: windowId, query: nil, archived: on)
            found = ShortID.matches(wanted, in: listed.map(\.id))
        }
        let rows = found.compactMap { id in listed.first { $0.id == id } }
        let ids = listed.map(\.id)
        guard let session = rows.first(where: { $0.id.lowercased() == wanted }) ?? (rows.count == 1 ? rows.first : nil) else {
            let named = rows.map { "\(AgentRefs.short($0.id, among: ids)) \u{201C}\(Self.title($0.title))\u{201D}" }.joined(separator: ", ")
            let name = URL(fileURLWithPath: folder).lastPathComponent
            return Self.failed(.noChat, rows.isEmpty ? "No chat in \(name) has the id \u{201C}\(ref.prefix(80))\u{201D}." : "Several past chats match that id: \(named). Name one by its id.")
        }
        if on {
            guard !session.archived else { return Self.failed(.refused, "It's archived already.") }
            if session.open { return Self.failed(.refused, "It's open: name it by its tab's id (kore_list_chats).") }
        } else {
            guard session.archived else { return Self.failed(.refused, "It isn't archived.") }
            // Put back only a chat this one opened: whose it is otherwise, the box can't tell yet.
            guard closedChats.first(where: { $0.id == session.id })?.isHelper(of: hc.id) == true else {
                return Self.failed(.notOwn, "Only you put back a chat this one didn't open (History's Unarchive).")
            }
        }
        _ = historyOp(.historyArchive, ControlArgs(on: on, sessionId: session.id), id: "box") { _ in }
        let short = AgentRefs.short(session.id, among: ids)
        let title = Self.title(session.title)
        let message = on ? Chat.archivedLine(title, short: short) : "\u{201C}\(title)\u{201D} is back in History. kore open \(short) opens it."
        return Self.ok(AgentDone(chat: session.id, message: message, short: short))
    }

    // MARK: Windows and tabs

    /// `window.close`: one of the box's windows (a folder it serves), named as `kore_list_chats`
    /// names it, closed as its close button closes it once nothing in it would be lost; its chats
    /// go to History (`AgentChannel.closeWindow`). A box's window is Device's; never the caller's own.
    func closeWindow(_ hc: HostChat, _ args: AgentArgs) -> Data {
        guard let ref = args.window?.trimmingCharacters(in: .whitespaces), !ref.isEmpty, ref.utf8.count <= 256 else {
            return Self.failed(.invalid, "Name the window: its name or its folder, as kore_list_chats shows it.")
        }
        let found = boxWindows(named: ref, of: hc)
        guard let (window, folder) = found.first else {
            // Not one of the box's: another device's, reached through Kore on the Mac.
            return Self.failed(.noWindow, ref.contains(":") && !ref.hasPrefix(Self.boxName + ":") ? Self.notConnected : "No Kore window is called \(ref.prefix(64)).")
        }
        guard found.count == 1 else {
            return Self.failed(.ambiguous, "Several windows go by that name: give its folder. " + found.map { Self.shownFolder($0.1) }.joined(separator: ", "))
        }
        if Self.standard(folder) == Self.standard(hc.record.folder) { return Self.failed(.refused, "That's this chat's own window.") }
        guard tier(hc) >= .device else {
            return Self.failed(.tier, "A box's window needs Arsenal's \(AgentTools.tierName("device")) tier; this chat has \(AgentTools.tierName(tier(hc).rawValue)). " + AgentTools.howLine)
        }
        let closing = chats.filter { Self.standard($0.record.folder) == Self.standard(folder) }
        for chat in closing {
            // Never forced: anything it would lose holds the close.
            if !chat.ownedHere { return Self.failed(.refused, "\u{201C}\(Self.title(chat.title))\u{201D} in it is being moved.") }
            var hold = Self.closeHold(chat)
            hold.lastTab = false
            if let refusal = hold.refusal { return Self.failed(.refused, "\u{201C}\(Self.title(chat.title))\u{201D} in it: " + refusal) }
        }
        closing.forEach(close)
        setClosed(folder, true)
        return Self.ok(AgentDone(chat: hc.id, message: "Closed the \(window.name) window."))
    }

    /// The box's windows `ref` names: its name, its folder as listed ("~/app", "mybox:~/app") or a
    /// path to it, as `kore_list_chats` shows a box's windows.
    func boxWindows(named ref: String, of hc: HostChat) -> [(LinkWindow, String)] {
        let named = historyFolder(ref, of: hc)
        return windows.compactMap { window in folder(windowId: window.id).map { (window, $0) } }.filter { window, folder in
            window.name == ref || window.path == ref || Self.shownFolder(folder) == ref || named.map { Self.standard($0) == Self.standard(folder) } == true
        }
    }

    /// `tab.show` with no device showing the box: nothing to bring to the front, said so once the
    /// chat is one it reaches.
    func showTab(_ hc: HostChat, _ args: AgentArgs) -> Data {
        changeable(args.chat, hc) { target in
            Self.failed(.noWindow, "No device is showing \(Self.boxName) right now: \u{201C}\(Self.title(target.title))\u{201D} is open here.")
        }
    }
}
