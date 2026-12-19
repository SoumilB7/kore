import Foundation
import KoreCore
import LinkProtocol
import src

extension HostDaemon {
    func chatOp(
        _ kind: ControlKind, _ args: ControlArgs, id: String, control: GrantControl, phone: Bool = false,
        reply: @escaping @MainActor (LinkMessage.Result) -> Void
    ) -> LinkMessage.Result? {
        func fail(_ code: ResultCode, _ message: String) -> LinkMessage.Result { .init(id: id, ok: false, code: code, message: message) }
        let done = LinkMessage.Result(id: id, ok: true)
        if kind == .arsenalStopAll {
            let spare = Set((args.spare ?? []).compactMap { chat($0)?.id })
            let on = chats.filter { hc in hc.arsenal != nil && !spare.contains(hc.id) }
            for hc in on { arsenalSaid(nil, hc) }
            broadcast(chats: on)
            if args.on == false { setSwitch(false, by: phone ? "phone" : "client", reason: "stop all") }
            return on.contains { $0.lowerHeld != nil } ? fail(.busy, HostChat.heldLine) : done
        }
        guard let hc = args.chatId.flatMap(chat) else { return fail(.goneChat, "No such chat on this box.") }
        if let refusal = Self.held(hc) { return fail(refusal.code, refusal.message) }
        defer { broadcast(chats: [hc]) }
        guard case .chat(let op) = kind.route else { return fail(.invalid, LinkPolicy.notTaken) }
        switch op {
        case .chatRename:
            let title = (args.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            hc.setTitle(title)
            hc.chat?.rename(title)
        case .chatSetAutoCompact:
            hc.setAutoCompact(args.at)
        case .chatSetDraft:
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
            let kept = (chat.command, chat.draft, chat.attachments)
            (chat.command, chat.draft, chat.attachments) = (nil, args.text ?? "", [])
            chat.sendAtReset()
            let went = chat.sendsAtReset != nil
            (chat.command, chat.draft, chat.attachments) = kept
            if !went { return fail(.busy, "There's no limit reset to send at.") }
        case .chatCompact:
            guard let chat = live(hc) else { return fail(.busy, "Too many CLIs are running on this box.") }
            Task {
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

    func forked(_ hc: HostChat, _ chat: Chat, _ start: ForkStart, draft: String, arsenal: Bool, fullAccess: Bool) -> HostChat? {
        let from: (from: String, at: String)? = if case .pending(let point) = start { (point.from, point.at) } else { nil }
        var settings = Self.said(hc)
        if from == nil { (settings.contextUsed, settings.contextWindow) = (nil, nil) }
        if !arsenal { settings.arsenal = nil }
        let mode = LinkPolicy.cappedMode(chat.controls.mode, provider: hc.record.provider, fullAccess: fullAccess)
        if let kept = settings.mode { settings.mode = LinkPolicy.cappedMode(kept, provider: hc.record.provider, fullAccess: fullAccess) }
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

    func forked(_ hc: HostChat, _ chat: Chat, _ start: ForkStart, draft: String, terms: OpenTerms) -> HostChat? {
        let from: (from: String, at: String)? = if case .pending(let point) = start { (point.from, point.at) } else { nil }
        var settings = Self.said(hc)
        if from == nil { (settings.contextUsed, settings.contextWindow) = (nil, nil) }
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

    // A restarted CLI gives its replayed history new ids, so a missing id is matched by message text.
    private func entry(_ id: String, in hc: HostChat, _ chat: Chat) -> TranscriptLog.Entry? {
        let entries = chat.transcriptView.entries
        if let entry = entries.first(where: { $0.id.uuidString == id }) { return entry }
        guard hc.txFollowed, let sent = hc.entries.first(where: { $0.id == id }), let text = sent.text else { return nil }
        let kind: TranscriptLog.Entry.Kind = sent.kind == .user ? .user : .answer
        return entries.last { $0.kind == kind && $0.text == text }
    }
}
