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
    /// A past chat being opened by a call, by its CLI and session, so a second call for it waits
    /// for that one and then judges for itself.
    typealias Opening = Task<Result<(hc: HostChat, opened: Bool), Refused>, Never>
}

/// Why an open wasn't made: the link's code, the agent channel's, and the words; `line`, an agent
/// refusal already said in full.
struct OpenRefusal: Error {
    let code: ResultCode
    let agent: AgentCode
    let message: String
    var line: Data?

    init(_ code: ResultCode, _ agent: AgentCode, _ message: String) {
        (self.code, self.agent, self.message) = (code, agent, message)
    }

    init(line: Data) {
        (code, agent, message) = (.busy, .refused, "")
        self.line = line
    }
}

/// What `commitOpen` did: the chat was open already (nothing applied to it), a kept box chat
/// came back, or a past session got a new box chat.
enum OpenOutcome: Equatable { case created, reopened, alreadyOpen }

/// What a chat a box chat's agent opens or forks starts with, written in its record before it
/// can show or start (RB1-16): its exact mode, no freer than the caller (`modeMost`, also through
/// its history's replay, H2), its ceiling only lowered, "Allow commands in Plan" off where that
/// would make it freer, its Arsenal off (the box's own word, S1), and the caller its opener.
struct OpenTerms {
    var mode: String
    var most: String
    var ceiling: Int
    var planAllowOff: Bool
    var opener: ArsenalOpener
    var origins: [String]

    func apply(to record: inout ChatRecord) {
        record.mode = mode
        record.modeMost = most
        record.modeCeiling = min(record.modeCeiling ?? .max, ceiling)
        if planAllowOff {
            record.planAllow = false
            record.controls?.planAllow = false
        }
        if record.arsenal != nil || record.arsenalUntil != nil {
            record.arsenal = nil
            record.arsenalUntil = nil
            record.arsenalRev = (record.arsenalRev ?? 0) + 1
        }
        record.arsenalByBox = true
        record.opener = opener
        record.origins = Array(origins.prefix(HostChat.originsKept))
    }
}

extension HostDaemon {
    // MARK: Open

    /// `chat.open`: a past chat of the caller's folder's History (another the box serves at
    /// Workspace), opened on the box as History opens it, its mode no freer than the caller's,
    /// its Arsenal off. A new chat for the limits when it wasn't open. What's checked here first
    /// is checked again as it opens (`openTerms`).
    func openPast(_ hc: HostChat, _ args: AgentArgs) async -> Data {
        guard let session = args.session?.trimmingCharacters(in: .whitespaces), !session.isEmpty, session.utf8.count <= 128 else {
            return Self.failed(.invalid, "Name the past chat: its session id, as kore history shows it.")
        }
        var folder = hc.record.folder
        if let named = args.folder {
            // Another device's folder: its History is there.
            guard let found = historyFolder(named, of: hc) else { return Self.failed(.noWindow, Self.notConnected) }
            if Self.standard(found) != Self.standard(folder) {
                guard tier(hc) >= .drive else { return Self.failed(.noWindow, Self.otherHistoryLine) }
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
            return Self.failed(found.isEmpty ? .noChat : .ambiguous, found.isEmpty ? "No past chat in \(name) has that id." : "Several past chats match that id: \(named). Name one by its id.")
        }
        switch await openSession(summary, folder: folder, under: hc, need: AgentCommand.open.tier) {
        case .failure(let refused): return refused.line
        case .success(let (target, opened)):
            let message = (opened ? "Opened \u{201C}\(Self.title(target.title))\u{201D}." : "It was open.") + arsenalPlaced(target, opened: opened, args, by: hc)
            return Self.ok(AgentDone(chat: target.id, message: message, short: AgentRefs.short(target.id)))
        }
    }

    static let otherHistoryLine = "Past chats can be read only for this chat's own folder: other folders need Workspace."

    /// The past chat open on the box for a box chat's agent, through the one open every caller
    /// uses (`commitOpen`), judged as it opens, not before its wait (CX2-1): no freer than the
    /// caller from its first start, its Arsenal off, the caller's helper, and spent from the
    /// caller's new chats in the same moment (the budget can't be raced, RV1-2). A second call for
    /// the same chat waits for the first, then judges for itself. `opened`: this call opened it.
    func openSession(_ summary: HistorySession, folder: String, under hc: HostChat, need: AgentTier) async -> Result<(hc: HostChat, opened: Bool), Refused> {
        let key = summary.provider + "\n" + summary.id
        if let underway = boxArsenal.opening[key] { _ = await underway.value }
        let opening: HostArsenal.Opening = Task { @MainActor [weak self] in
            guard let self else { return .failure(Refused(Self.failed(.refused, "Kore couldn't open that chat."))) }
            var provider = summary.provider
            var title: String?
            // A past session no box chat holds: its CLI's list says it's there (the one wait).
            if self.boxChat(summary.id) == nil {
                guard let (cli, listed) = await self.pastSession(summary.id, named: summary.provider, folder: folder) else {
                    return .failure(Refused(Self.failed(.noChat, "That chat isn't in this folder's history any more.")))
                }
                provider = cli
                title = listed.title.isEmpty ? nil : listed.title
            }
            let outcome = self.commitOpen(summary.id, provider: provider, folder: folder, title: title, ceiling: nil, unarchives: false) { record in
                self.openTerms(record, provider: provider, folder: folder, under: hc, need: need).map { Optional($0) }
            }
            switch outcome {
            case .failure(let refused): return .failure(Refused(refused.line ?? Self.failed(refused.agent, refused.message)))
            case .success(let (made, how)):
                guard how != .alreadyOpen else { return .success((made, false)) }
                self.spentNew(made, by: hc)
                self.broadcast(chats: [made])
                return .success((made, true))
            }
        }
        boxArsenal.opening[key] = opening
        let done = await opening.value
        if boxArsenal.opening[key] == opening { boxArsenal.opening[key] = nil }
        return done
    }

    /// What a box chat's agent may open or fork a chat with, judged now (CX2-1): the caller still
    /// open here with its tier, the folder still served and in its reach, room for a new chat, and
    /// the chat (`record`, nil for a session no box chat holds) no freer than the caller unless
    /// it's the caller's own helper (put back under it); one always allowed by its user, only by
    /// a caller that is too. Its terms (`OpenTerms`), or why not, in the Mac's words.
    func openTerms(_ record: ChatRecord?, provider id: String, folder: String, under hc: HostChat, need: AgentTier) -> Result<OpenTerms, OpenRefusal> {
        guard chats.contains(where: { $0 === hc }), hc.ownedHere else { return .failure(OpenRefusal(line: Self.failed(.refused, "This chat isn't open here any more."))) }
        let has = tier(hc)
        guard has >= need else {
            return .failure(OpenRefusal(line: Self.failed(.tier, "This needs Arsenal's \(AgentTools.tierName(need.rawValue)) tier; this chat has \(AgentTools.tierName(has.rawValue)) now. " + AgentTools.howLine)))
        }
        guard config.folders.contains(folder), !HostConfig.missing(folder) else { return .failure(OpenRefusal(line: Self.failed(.noWindow, "That folder isn't on this box."))) }
        if Self.standard(folder) != Self.standard(hc.record.folder), has < .drive { return .failure(OpenRefusal(line: Self.failed(.noWindow, Self.otherHistoryLine))) }
        if let refused = roomForNew(hc) { return .failure(OpenRefusal(line: refused)) }
        guard let provider = Registry.provider(id) else { return .failure(OpenRefusal(line: Self.failed(.refused, "Kore runs claude or codex."))) }
        let rank = rank(hc)
        if let record {
            let kept = Self.keptRank(record, provider: provider)
            if kept.always, !rank.always { return .failure(OpenRefusal(line: Self.failed(.notOwn, Chat.freerLine(always: true)))) }
            let freer = !Chat.noFreer(kept.id, unreviewed: kept.unreviewed, than: rank.id, unreviewed: rank.unreviewed)
            if freer, !ArsenalHelpers.isHelper(record.opener, of: hc.id) { return .failure(OpenRefusal(line: Self.failed(.notOwn, Chat.freerLine(always: false)))) }
        }
        // Its modes no freer than the caller's, and never above what a box chat goes to from
        // Arsenal (Auto), by the ladder Arsenal ranks on, not a level (H2).
        let allowed = provider.modes.filter { $0.listed || $0.id == CodexModes.readOnly }.filter {
            Chat.noFreer($0.id, unreviewed: false, than: rank.id, unreviewed: rank.unreviewed) && LinkPolicy.cappedMode($0.id, provider: provider.id) == $0.id
        }
        guard let most = allowed.max(by: { Chat.modeLevel($0.id) < Chat.modeLevel($1.id) }) else {
            let label = hc.chat?.controls.activeMode.label ?? hc.provider.modes.first { $0.id == rank.id }?.label ?? rank.id
            return .failure(OpenRefusal(line: Self.failed(.refused, "Only you can open a \(provider.name) chat from this one: its lowest mode does more on its own than \(label).")))
        }
        // Its own mode where the caller may have it, else the freest it may.
        let mode = record?.mode.flatMap { kept in allowed.contains { $0.id == kept } ? kept : nil } ?? most.id
        let allow = record?.planAllow ?? record?.controls?.planAllow ?? false
        let planAllowOff = allow && !Chat.noFreer(mode, unreviewed: true, than: rank.id, unreviewed: rank.unreviewed)
        let ceiling = min(provider.ceiling(picking: most.id), LinkPolicy.raiseCap.rawValue)
        let opener = ArsenalOpener(by: hc.id, turn: hc.chat?.arsenalTurn)
        return .success(OpenTerms(mode: mode, most: most.id, ceiling: ceiling, planAllowOff: planAllowOff, opener: opener, origins: [hc.id] + hc.arsenalOrigins.filter { $0 != hc.id }))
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
        if bySession.count == 1 { return await sendOpen(bySession[0], hc, args.text, when: args.when, report: args.report) }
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
        switch await openSession(summary, folder: window, under: hc, need: AgentCommand.send.tier) {
        case .failure(let refused): return refused.line
        case .success(let (target, opened)):
            // Opened, it must be one this caller reads and drives, as `chat.send` would find it.
            guard readable(hc).contains(where: { $0 === target }) else {
                if opened { closeAgain(target) }
                return Self.failed(.notOwn, "This chat can't reach it now: nothing was opened or sent.")
            }
            let line = await sendOpen(target, hc, text, when: args.when, report: args.report)
            guard opened else { return line }
            // Refused as it went (RB1-7): what this call opened closes again, nothing lost.
            if Self.refusedLine(line) {
                closeAgain(target)
                return line
            }
            return Self.led("Opened \u{201C}\(Self.title(target.title))\u{201D}. ", line, short: AgentRefs.short(target.id))
        }
    }

    /// A chat a call opened and then couldn't use: back to History as it was, when nothing in it
    /// would be lost.
    func closeAgain(_ hc: HostChat) {
        var hold = Self.closeHold(hc)
        hold.lastTab = false
        guard chats.contains(where: { $0 === hc }), hold.refusal == nil else { return }
        close(hc)
    }

    static func refusedLine(_ line: Data) -> Bool {
        ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["ok"] as? Bool == false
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
            return Self.failed(.refused, "A box chat can't be forked into another CLI: fork it in \(target.provider.name).")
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
        if case .failure(let refused) = openTerms(target.record, provider: target.record.provider, folder: target.record.folder, under: hc, need: AgentCommand.fork.tier) {
            return refused.line ?? Self.failed(refused.agent, refused.message)
        }
        guard let chat = live(target) else { return Self.failed(.refused, "Too many CLIs are running on this box.") }
        await chat.startOnce()
        // Where it forks first, as the Mac says it (a chat that hasn't answered), then its session.
        let point = Self.forkPoint(args.at.map { String($0.prefix(4096)) }, in: chat.transcriptView.entries)
        if case .failure(let refusal) = point { return Self.failed(.refused, refusal.message) }
        guard chat.sessionId != nil else { return Self.failed(.refused, "This chat can't be forked yet.") }
        let start: ForkStart
        var draft = ""
        switch point {
        case .failure(let refusal): return Self.failed(.refused, refusal.message)
        case .success(let (entry, after)):
            guard let found = after ? await chat.forkStart(after: entry) : await chat.forkStart(entry) else {
                return Self.failed(.refused, "Couldn't fork it: the chat says why.")
            }
            start = found
            if !after, entry.kind == .user { draft = entry.text }
        }
        // All of it again after the waits for the CLI (CX2-1): the caller, its tier and reach, the
        // chat still open here and in reach, no freer than the caller, room for a new one; and
        // what the fork starts with, the same as an open's (`OpenTerms`).
        guard chats.contains(where: { $0 === target }), target.ownedHere else { return Self.failed(.noChat, "That chat closed or moved meanwhile: nothing was forked.") }
        if target !== hc, let refused = drivable(target, hc) { return refused }
        var now = target.record
        now.mode = chat.controls.mode
        let terms: OpenTerms
        switch openTerms(now, provider: target.record.provider, folder: target.record.folder, under: hc, need: AgentCommand.fork.tier) {
        case .failure(let refused): return refused.line ?? Self.failed(refused.agent, refused.message)
        case .success(let made): terms = made
        }
        let message = args.text.flatMap { $0.isEmpty ? nil : $0 }
        guard let made = forked(target, chat, start, draft: message == nil ? draft : "", terms: terms) else {
            return Self.failed(.noWindow, "That folder isn't on this box.")
        }
        if let launch { made.setModel(launch) }
        spentNew(made, by: hc)
        var said = "Forked it."
        if let message {
            if let fork = live(made) {
                switch fork.arsenalSend(made.isHelper(of: hc.id) ? HelperRule.applied(message) : message, from: callerName(hc), sender: callerSender(hc), reportTo: args.report == false ? nil : hc.chat?.id) {
                case .success: said += " Sent."
                case .failure(let refusal): said += " " + refusal.message
                }
                armIdle(made)
            } else {
                said += " Too many CLIs are running on this box."
            }
        }
        broadcast(chats: [made])
        said += arsenalPlaced(made, opened: true, args, by: hc)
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
        // Both lists: a short id is judged among every chat of the folder's History, archived or
        // not, before either is taken (CX2-7).
        let listed = await history(windowId: windowId, query: nil, archived: false) + history(windowId: windowId, query: nil, archived: true)
        let rows = ShortID.matches(wanted, in: listed.map(\.id)).compactMap { id in listed.first { $0.id == id } }
        let ids = listed.map(\.id)
        guard let session = rows.first(where: { $0.id.lowercased() == wanted }) ?? (rows.count == 1 ? rows.first : nil) else {
            let named = rows.map { "\(AgentRefs.short($0.id, among: ids)) \u{201C}\(Self.title($0.title))\u{201D}" }.joined(separator: ", ")
            let name = URL(fileURLWithPath: folder).lastPathComponent
            return rows.isEmpty
                ? Self.failed(.noChat, "No chat in \(name) has the id \u{201C}\(ref.prefix(80))\u{201D}.")
                : Self.failed(.ambiguous, "Several past chats match that id: \(named). Name one by its id.")
        }
        // Judged now, after the lists, by what the box holds now (CX2-1): the caller and its tier,
        // and the chat open, archived, moved or whose helper it is as it is now.
        let need = on ? AgentCommand.archive.tier : AgentCommand.unarchive.tier
        guard chats.contains(where: { $0 === hc }), tier(hc) >= need else { return Self.failed(.tier, "This chat's Arsenal tier changed meanwhile: nothing was changed.") }
        let box = boxChat(session.id)
        if let box, !box.ownedHere { return Self.failed(.refused, "That chat runs on another device now.") }
        let archived = pastArchived(session.id)
        if on {
            if box.map({ open in chats.contains { $0 === open } }) == true { return Self.failed(.refused, "It's open: name it by its tab's id (kore_list_chats).") }
            guard !archived else { return Self.failed(.refused, "It's archived already.") }
        } else {
            guard archived else { return Self.failed(.refused, "It isn't archived.") }
            // Put back only a chat this one opened: whose it is otherwise, the box can't tell yet.
            guard box?.isHelper(of: hc.id) == true else {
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
        // A command running in one of its terminals holds it too (the Mac's close does).
        if terminals.busy(in: folder) { return Self.failed(.refused, "A terminal in it is running a command: it stays open.") }
        // The chats checked, closed together; History's keeping after, once, so the close can't
        // push out what it closes (CX2-6). Kept first as one batch of exactly these (F23): a close
        // cut short finishes at the next start.
        guard layoutStore.begin(CloseBatch(folder: folder, chatIds: closing.map(\.id), at: layoutStore.now())) else {
            return Self.failed(.refused, "\(Self.boxName) couldn't save the close before making it: nothing was closed.")
        }
        for chat in closing { close(chat, prune: false) }
        let saved = setClosed(folder, true)
        pruneClosed()
        if saved { layoutStore.end() }
        guard saved else {
            return Self.failed(.refused, "Its chats are closed (in History), but \(Self.boxName) couldn't save the window as closed: it may show again after a restart.")
        }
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
}
