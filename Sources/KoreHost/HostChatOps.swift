import Foundation
import KoreCore
import LinkProtocol
import src

/// Link 1.9: a chat's own operations from a client's control kinds (`chat.rename`, `chat.fork`, …),
/// as a Mac window's menus and buttons do them, on the box's own chat. Each was allowed by
/// `LinkPolicy.checkBox` first. A full grant driving the chat does the same through `chat.call`.
extension HostDaemon {
    func chatOp(
        _ kind: ControlKind, _ args: ControlArgs, id: String, control: GrantControl, phone: Bool = false,
        reply: @escaping @MainActor (LinkMessage.Result) -> Void
    ) -> LinkMessage.Result? {
        func fail(_ code: ResultCode, _ message: String) -> LinkMessage.Result { .init(id: id, ok: false, code: code, message: message) }
        let done = LinkMessage.Result(id: id, ok: true)
        if kind == .arsenalStopAll {
            // One owed to a box away leaves on only the chats the Mac turned on again after it
            // (T2); any other, turned on here meanwhile or not, stops (FC2-2: no clocks compared).
            let spare = Set((args.spare ?? []).compactMap { chat($0)?.id })
            let on = chats.filter { hc in hc.arsenal != nil && !spare.contains(hc.id) }
            // Each stops at once; one not saved yet is held, and the Mac keeps owing the Stop all (M3).
            for hc in on { arsenalSaid(nil, hc) }
            broadcast(chats: on)
            // A Mac's switch turned off (F9): the box's goes off with it, kept as a lower is.
            if args.on == false { setSwitch(false, by: phone ? "phone" : "client", reason: "stop all") }
            return on.contains { $0.lowerHeld != nil } ? fail(.busy, HostChat.heldLine) : done
        }
        guard let hc = args.chatId.flatMap(chat) else { return fail(.goneChat, "No such chat on this box.") }
        // A chat being moved, or held by a Mac, changes only there (`apply` says so first too).
        if let refusal = Self.held(hc) { return fail(refusal.code, refusal.message) }
        defer { broadcast(chats: [hc]) }
        guard case .chat(let op) = kind.route else { return fail(.invalid, LinkPolicy.notTaken) }
        switch op {
        case .chatRename:
            let title = (args.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            hc.setTitle(title)
            // A running CLI takes it as its own title too.
            hc.chat?.rename(title)
        case .chatSetAutoCompact:
            hc.setAutoCompact(args.at)
        case .chatSetDraft:
            // The pictures first: a draft whose picture wasn't uploaded changes nothing.
            if let files = args.files, case .failure(let failure) = setDraftFiles(files, hc) { return fail(failure.code, failure.message) }
            if args.text != nil || args.files == nil { hc.setDraft(args.text ?? "") }
        case .chatSetArsenal:
            if let refused = tierSaid(args.tier == "off" ? nil : args.tier, until: nil, rev: args.rev, hc) { return fail(refused.code, refused.line) }
        case .chatCancelContinue:
            hc.chat?.cancelContinue()
        case .chatRetry:
            guard let chat = hc.chat else { return fail(.busy, "Nothing to retry there.") }
            if let turn = args.turnId {
                guard chat.transcriptView.retryableTurn == turn, !chat.isBusy else { return fail(.busy, "Nothing to retry there.") }
                chat.retryTurn(turn)
            } else {
                guard chat.connection == .stalled else { return fail(.busy, "Nothing to retry there.") }
                chat.retryStalled()
            }
        case .chatContinue:
            guard let chat = live(hc) else { return fail(.busy, "Too many CLIs are running on this box.") }
            guard !chat.isBusy else { return fail(.busy, "No turn to continue.") }
            chat.continueTurn()
        case .chatSendAtReset:
            guard let chat = hc.chat, chat.limitReset != nil, chat.sendsAtReset == nil, !chat.isBusy else {
                return fail(.busy, "There's no limit reset to send at.")
            }
            // As the composer's ring does, without keeping the text in the box chat's composer.
            let kept = (chat.command, chat.draft, chat.attachments)
            (chat.command, chat.draft, chat.attachments) = (nil, args.text ?? "", [])
            chat.sendAtReset()
            let went = chat.sendsAtReset != nil
            (chat.command, chat.draft, chat.attachments) = kept
            if !went { return fail(.busy, "There's no limit reset to send at.") }
        case .chatCompact:
            guard let chat = live(hc) else { return fail(.busy, "Too many CLIs are running on this box.") }
            Task {
                // A chat whose CLI is stopped starts it (its session) first.
                await chat.startOnce()
                guard chat.canCompact else { return reply(fail(.busy, "The chat can't compact right now.")) }
                chat.compact(instructions: args.instructions ?? "")
                reply(done)
            }
            return nil
        case .chatFork:
            guard let chat = live(hc) else { return fail(.busy, "Too many CLIs are running on this box.") }
            Task { reply(await fork(hc, chat, args, id: id, arsenal: control == .full, fullAccess: control == .full && !phone)) }
            return nil
        case .chatRollback:
            guard let chat = live(hc) else { return fail(.busy, "Too many CLIs are running on this box.") }
            guard !chat.isBusy else { return fail(.busy, Chat.rollbackBusy) }
            guard !chat.isRollingBack else { return fail(.busy, Chat.rollbackUnderway) }
            Task {
                await chat.startOnce()
                guard let entry = entry(args.entryId ?? "", in: hc, chat) else { return reply(fail(.invalid, "No message to go back to there.")) }
                // One at a time with a Mac's (`Chat.rollBackForwarded`), whichever came first.
                guard !chat.isRollingBack, !chat.isBusy else { return reply(fail(.busy, chat.isBusy ? Chat.rollbackBusy : Chat.rollbackUnderway)) }
                if args.after == true { chat.rollBack(after: entry) } else { chat.rollBack(entry) }
                reply(done)
            }
            return nil
        case .chatClose, .chatSelect, .chatSetModel, .chatSetEffort, .chatSetFast, .chatSetPlanAllow:
            return fail(.invalid, LinkPolicy.notTaken)
        }
        return done
    }

    /// A fork of the chat as a Mac's message actions make one: from a user message (that message
    /// in the fork's draft, not sent), after an answer (`after`), or from its end (`after` with no
    /// message). It's a new chat in the same folder, "<title> (fork)", with the chat's settings
    /// (`ChatSettings`: its login, auto-compact point, fast, plan, Arsenal tier; not its draft).
    /// `arsenal` false: its Arsenal stays off (a grant without full control can't turn it on).
    /// `fullAccess` false: a fork of a chat in Full access starts at Auto (a phone's, a standard grant's).
    private func fork(_ hc: HostChat, _ chat: Chat, _ args: ControlArgs, id: String, arsenal: Bool, fullAccess: Bool) async -> LinkMessage.Result {
        func fail(_ code: ResultCode, _ message: String) -> LinkMessage.Result { .init(id: id, ok: false, code: code, message: message) }
        await chat.startOnce()
        guard chat.sessionId != nil else { return fail(.busy, "This chat can't be forked yet.") }
        let after = args.after == true
        let start: ForkStart?
        var draft = ""
        if let entryId = args.entryId {
            guard let entry = entry(entryId, in: hc, chat) else { return fail(.invalid, "No message to fork from there.") }
            if after {
                start = await chat.forkStart(after: entry)
            } else {
                start = await chat.forkStart(entry)
                draft = entry.text
            }
        } else {
            start = try? await chat.connect().forkAtEnd()
        }
        guard let start else { return fail(.busy, "Couldn't fork it: the chat says why.") }
        guard let made = forked(hc, chat, start, draft: draft, arsenal: arsenal, fullAccess: fullAccess) else { return fail(.goneFolder, "That folder isn't on this box.") }
        return .init(id: id, ok: true, chatId: made.id, windowId: Self.windowID(made.record.folder))
    }

    /// The fork itself, from where its CLI said it starts: a new chat in the same folder, "<title>
    /// (fork)", with the chat's settings (`fork`'s rules), `draft` in its composer. Nil: the folder
    /// is no longer the box's.
    func forked(_ hc: HostChat, _ chat: Chat, _ start: ForkStart, draft: String, arsenal: Bool, fullAccess: Bool) -> HostChat? {
        let from: (from: String, at: String)? = if case .pending(let point) = start { (point.from, point.at) } else { nil }
        var settings = Self.said(hc)
        if !arsenal { settings.arsenal = nil }
        let mode = LinkPolicy.cappedMode(chat.controls.mode, provider: hc.record.provider, fullAccess: fullAccess)
        if let kept = settings.mode { settings.mode = LinkPolicy.cappedMode(kept, provider: hc.record.provider, fullAccess: fullAccess) }
        // Its history may end higher than it starts: its CLI never goes there by itself.
        if !fullAccess { settings.modeCeiling = min(chat.modeCeiling ?? .max, LinkPolicy.raiseCap.rawValue) } else { settings.modeCeiling = chat.modeCeiling }
        guard
            let made = newChat(
                folder: hc.record.folder, provider: hc.record.provider, modelId: chat.controls.modelId ?? chat.launchModel, fork: from,
                title: "\(chat.title) (fork)", mode: mode, effort: chat.controls.effort ?? chat.launchEffort, settings: settings)
        else { return nil }
        if !draft.isEmpty {
            made.setDraft(draft)
            broadcast(chats: [made])
        }
        return made
    }

    /// A box chat agent's fork (`forkChat`): the chat's settings, but what it starts with (its
    /// mode, ceiling, Arsenal and opener) in its first write (`OpenTerms`, RB1-16).
    func forked(_ hc: HostChat, _ chat: Chat, _ start: ForkStart, draft: String, terms: OpenTerms) -> HostChat? {
        let from: (from: String, at: String)? = if case .pending(let point) = start { (point.from, point.at) } else { nil }
        var settings = Self.said(hc)
        (settings.arsenal, settings.opener, settings.modeCeiling, settings.mode) = (nil, nil, nil, nil)
        if terms.planAllowOff { settings.planAllow = false }
        guard
            let made = newChat(
                folder: hc.record.folder, provider: hc.record.provider, modelId: chat.controls.modelId ?? chat.launchModel, fork: from,
                title: "\(chat.title) (fork)", mode: terms.mode, effort: chat.controls.effort ?? chat.launchEffort, settings: settings, shape: terms.apply)
        else { return nil }
        if !draft.isEmpty {
            made.setDraft(draft)
            broadcast(chats: [made])
        }
        return made
    }

    /// A message by the id a client holds: the live chat's, else the message with the same words
    /// (a CLI started again names its history anew).
    private func entry(_ id: String, in hc: HostChat, _ chat: Chat) -> TranscriptLog.Entry? {
        let entries = chat.transcriptView.entries
        if let entry = entries.first(where: { $0.id.uuidString == id }) { return entry }
        // Only a log a watching client already has read in: nothing is read into memory for it.
        guard hc.txFollowed, let sent = hc.entries.first(where: { $0.id == id }), let text = sent.text else { return nil }
        let kind: TranscriptLog.Entry.Kind = sent.kind == .user ? .user : .answer
        return entries.last { $0.kind == kind && $0.text == text }
    }
}
