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

extension AgentChannel {
    func ruled(_ text: String, to chat: Chat, _ client: Client) -> String {
        guard let own = callerChat(client), chat !== own, chat.isHelper(of: Workspace.openerKey(own)) else { return text }
        return HelperRule.applied(text)
    }

    func sendChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        var scope: Workspace?
        if args.folder != nil {
            guard let window = window(args, client, id) else { return nil }
            guard let own = callerChat(client), let home = AgentReads.workspace(of: own) else {
                fail(client, id, .noWindow, "Only a chat in Kore sends to another.")
                return nil
            }
            guard onDevice(window, from: home, client, id) else { return nil }
            scope = window
        }
        if let ref = args.chat, !ref.isEmpty, case .none = lookup(ref, client, in: scope).found {
            return wake(ref, args, client, id, in: scope)
        }
        guard let chat = other(args, client, id, in: scope) else { return nil }
        return sendOpen(chat, args, client, id)
    }

    private func sendOpen(_ chat: Chat, _ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let text = args.text, text.utf8.count <= Self.textMax else {
            fail(client, id, .invalid, "Say the message, \(Self.textMax / 1024) KiB at most.")
            return chat.id.uuidString
        }
        if let free = sendBudgets[client.key, default: RateLimiter(limit: Self.sendsPerMinute, per: 60)].nextFree() {
            fail(client, id, .limit, "\(Self.sendsPerMinute) messages a minute at most: " + Self.freesUp(free))
            return chat.id.uuidString
        }
        delivered(chat, text, lead: "", spend: true, named: false, reportTo: reportTo(args, client), when: Self.when(args), client, id)
        return chat.id.uuidString
    }


    @MainActor
    private final class WakeAnswer {
        var answered = false
        var patience: Task<Void, Never>?
    }

    private struct WakeRefusal: Error {
        let code: AgentCode
        let text: String
    }

    struct WakeKey: Hashable {
        let window: ObjectIdentifier
        let session: String
    }

    package static var wakePatience: Duration = .seconds(40)

    static func awayLine(_ alias: String) -> String {
        "\(NodeNames.name(alias)) can't be reached now: Kore keeps the message and sends it once it's back"
    }

    private func wake(_ ref: String, _ args: AgentArgs, _ client: Client, _ id: String, in scope: Workspace?) -> String? {
        let quoted = "\u{201C}\(ref.prefix(80))\u{201D}"
        guard let own = callerChat(client), let home = AgentReads.workspace(of: own) else {
            fail(client, id, .noChat, "No open chat matches \(quoted).")
            return nil
        }
        let window = scope ?? home
        let place = window.boxFolder ?? LinkSnapshot.homeRelative(window.folder.path)
        let wanted = ref.trimmingCharacters(in: .whitespaces).lowercased()
        let readable = AgentReads.readable(own: client.chat).filter { scope == nil || AgentReads.workspace(of: $0) === scope }
        let bySession = readable.filter { chat in
            guard let session = chat.listedId?.lowercased() else { return false }
            return ShortID.names(wanted, session)
        }
        if bySession.count == 1 {
            guard let chat = otherThan(client, bySession[0], id) else { return bySession[0].id.uuidString }
            return sendOpen(chat, args, client, id)
        }
        if bySession.count > 1 {
            let names = bySession.map { "\(AgentReads.short($0.id.uuidString)) \u{201C}\(AgentReads.title($0.title))\u{201D}" }
            fail(client, id, .ambiguous, "Several open chats' sessions start with \(quoted): " + names.joined(separator: ", ") + ".")
            return nil
        }
        guard let text = args.text, text.utf8.count <= Self.textMax else {
            fail(client, id, .invalid, "Say the message, \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        if let refusal = Chat.arsenalRefusal(text) {
            fail(client, id, .refused, refusal.message)
            return nil
        }
        if Chat.arsenalLead(text) == "/" {
            fail(client, id, .refused, "\(quoted) isn't open, and a \u{201C}/\u{201D} command goes only to an open chat, whose list has it: open it first (kore open).")
            return nil
        }
        if let free = sendBudgets[client.key, default: RateLimiter(limit: Self.sendsPerMinute, per: 60)].nextFree() {
            fail(client, id, .limit, "\(Self.sendsPerMinute) messages a minute at most: " + Self.freesUp(free))
            return nil
        }
        guard roomForNew(client, id) else { return nil }
        let lookups = ObjectIdentifier(window)
        let previous = wakeLookups[lookups]
        let token = UUID()
        let lookup = Task { @MainActor [weak self, weak client] in
            await previous?.task.value
            defer { if self?.wakeLookups[lookups]?.token == token { self?.wakeLookups[lookups] = nil } }
            var past = await window.arsenalPast(fresh: false)
            var found = AgentRefs.resolvePast(ref, sessions: past.map { (id: $0.id, title: $0.title, archived: $0.archived) })
            if case .none = found {
                past = await window.arsenalPast(fresh: true)
                found = AgentRefs.resolvePast(ref, sessions: past.map { (id: $0.id, title: $0.title, archived: $0.archived) })
            }
            guard let self, let client, AgentChannel.current === self, self.tier(client) >= .own else { return }
            let summary: SessionSummary
            switch found {
            case .none:
                return self.fail(client, id, .noChat, "No open or past chat matches \(quoted) in \(place).")
            case .ambiguous(let ids):
                let byId = Dictionary(past.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                let names = ids.compactMap { byId[$0] }.map { "\(AgentRefs.short($0.id)) \u{201C}\(AgentReads.title($0.title))\u{201D}" }
                return self.fail(client, id, .ambiguous, "Several past chats match \(quoted): " + names.joined(separator: ", ") + ". Name one by its id; nothing was sent.")
            case .session(let session):
                guard let found = past.first(where: { $0.id == session }) else { return self.fail(client, id, .noChat, "No open or past chat matches \(quoted) in \(place).") }
                summary = found
            }
            let title = "\u{201C}\(AgentReads.title(summary.title))\u{201D}"
            guard window.folder.standardizedFileURL.path == home.folder.standardizedFileURL.path else {
                return self.fail(
                    client, id, .notOwn,
                    "\(title) is in History in \(place), another folder: opened from here its Arsenal is off, so this chat couldn't reach it. Nothing was opened or sent.")
            }
            self.wakeAndSend(summary, in: window, text: text, quiet: args.silent == true, report: args.report != false, when: Self.when(args), client, id)
        }
        wakeLookups[lookups] = (token, lookup)
        return nil
    }


    private func wakeAndSend(
        _ summary: SessionSummary, in window: Workspace, text: String, quiet: Bool, report: Bool, when: SendWhen, _ client: Client, _ id: String
    ) {
        let key = WakeKey(window: ObjectIdentifier(window), session: summary.id)
        let first = waking[key] == nil
        guard let own = callerChat(client) else { return fail(client, id, .noWindow, "This chat closed.") }
        waking[key, default: []].append { [weak self, weak client] result in
            guard let self, let client, AgentChannel.current === self, self.tier(client) >= .own else { return }
            switch result {
            case .failure(let refusal):
                self.fail(client, id, .refused, refusal.message)
            case .success(let (chat, opened)):
                if opened && first { self.spentNew(chat, client) }
                self.sendWoken(chat, opened: opened && first, text: text, report: report, when: when, client, id)
            }
        }
        guard first else { return }
        Task { @MainActor [weak self] in
            let result = await window.arsenalOpen(session: summary.id, under: own, quiet: quiet)
            guard let self else { return }
            for send in self.waking.removeValue(forKey: key) ?? [] { send(result) }
        }
    }

    private func sendWoken(_ chat: Chat, opened: Bool, text: String, report: Bool, when: SendWhen, _ client: Client, _ id: String) {
        let title = "\u{201C}\(AgentReads.title(chat.title))\u{201D}"
        let lead = opened ? "Opened \(title). " : ""
        guard AgentReads.readable(own: client.chat).contains(where: { $0 === chat }) else {
            return fail(client, id, .notOwn, lead + "This chat can't reach it now: not sent.")
        }
        guard otherThan(client, chat, id) != nil else { return }
        if let free = sendBudgets[client.key, default: RateLimiter(limit: Self.sendsPerMinute, per: 60)].nextFree() {
            return fail(client, id, .limit, lead + "\(Self.sendsPerMinute) messages a minute at most: " + Self.freesUp(free))
        }
        if opened { _ = placed(chat, opened: true, AgentArgs(), client) }
        delivered(chat, text, lead: lead, spend: true, reportTo: report ? callerChat(client)?.id : nil, when: when, client, id)
    }

    static func when(_ args: AgentArgs) -> SendWhen { SendWhen.of(args.when, else: .queue) }

    func delivered(
        _ chat: Chat, _ text: String, lead: String, spend: Bool, opened: Bool = false, named: Bool = true, early: Bool = false, reportTo: UUID?,
        when: SendWhen = .now, _ client: Client, _ id: String
    ) {
        let text = ruled(text, to: chat, client)
        let chatId = chat.id.uuidString
        let short = AgentReads.short(chatId)
        let queued = chat.status.isRunning
        let held = when == .queue && !chat.queueGoesNow
        let once = WakeAnswer()
        let answer: @MainActor (Result<String, WakeRefusal>) -> Void = { [weak self, weak client] outcome in
            guard !once.answered else { return }
            once.answered = true
            once.patience?.cancel()
            guard let self, let client else { return }
            switch outcome {
            case .success(let said):
                if spend { self.callerChat(client)?.arsenalDid(.message) }
                self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: lead + said, short: named ? short : nil)))
            case .failure(let refusal):
                self.fail(client, id, refusal.code, lead + refusal.text + (opened && refusal.code != .noChat ? " It's open as \(short) (kore_close closes it)." : ""))
            }
        }
        let outcome = chat.arsenalSend(text, from: callerName(client), sender: callerSender(client), reportTo: reportTo, when: when) { taken in
            switch taken {
            case .success: answer(.success(held ? Chat.heldLine : queued ? "Sent into its running turn: its CLI takes it as that turn allows." : "Sent."))
            case .failure(let error):
                if AgentReads.chatsByID()[chatId] == nil {
                    answer(.failure(WakeRefusal(code: .noChat, text: "It closed before its CLI took the message: not sent.")))
                } else {
                    answer(.failure(WakeRefusal(code: .refused, text: "Not sent: \(chat.provider.name) couldn't take it (\(Chat.reason(error))).")))
                }
            }
        }
        switch outcome {
        case .failure(let refusal):
            answer(.failure(WakeRefusal(code: .refused, text: refusal.message)))
        case .success:
            if spend { _ = sendBudgets[client.key, default: RateLimiter(limit: Self.sendsPerMinute, per: 60)].take() }
            guard !once.answered else { return }
            if early {
                answer(.success("Its CLI is starting: the message goes once it's up (kore_wait \(short) waits for it)."))
                return
            }
            if let alias = chat.boxAway {
                answer(.success(Self.awayLine(alias) + " (kore log \(short) shows it)."))
                return
            }
            once.patience = Task { @MainActor in
                try? await Task.sleep(for: Self.wakePatience)
                guard !Task.isCancelled else { return }
                let line = chat.isWaitingForNetwork ? "Offline: it sends when the network is back" : "Its CLI is still starting: the message goes once it has"
                answer(.success(line + " (kore log \(short) shows it)."))
            }
        }
    }
}
