import AgentTools
import Foundation
import LinkProtocol
import src

extension HostDaemon {
    static let asksPerHour = 20

    var asksHere: Bool { layoutActive }

    func asksHere(_ hc: HostChat, _ ref: String?) -> Bool { asksHere && resolvesHere(hc, ref, byID: true) }

    func askKeptHere(_ id: Any?) -> Bool {
        guard asksHere, let id = (id as? String)?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return askLedger.ask(id) != nil
    }

    private func shownName(_ chatId: String) -> String {
        (chat(chatId) ?? closedChats.first { $0.id == chatId }).map { Self.title($0.title) } ?? AgentRefs.short(chatId)
    }

    private func refuseLine(_ hc: HostChat, _ what: String, _ why: String) -> Data {
        let text = "Not \(what): \(why)"
        hc.chat?.note("⊘ " + text)
        return Self.failed(.refused, text)
    }

    func mayAsk(_ asker: HostChat, _ target: HostChat) -> Bool {
        let needs: AgentTier = Self.standard(asker.record.folder) == Self.standard(target.record.folder) ? AgentCommand.ask.tier : .drive
        return tier(asker) >= max(needs, AgentCommand.ask.tier)
    }

    func askChat(_ hc: HostChat, _ args: AgentArgs) -> Data {
        guard let question = args.text?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty, question.utf8.count <= ArsenalRules.textMax else {
            return Self.failed(.invalid, "Say the question, \(ArsenalRules.textMax / 1024) KiB at most.")
        }
        if MessageSender.serviceLed(question) { return Self.failed(.refused, Chat.serviceLedRefusal.message) }
        guard let ref = args.chat, !ref.isEmpty, ref.utf8.count <= 128 else {
            return refuseLine(hc, "asked", "name the chat by its short id (kore ls) or its full id")
        }
        let shown = Dictionary(readable(hc).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let named = { (ids: [String]) in ids.compactMap { shown[$0] }.map { "\(AgentRefs.short($0.id)) “\(Self.title($0.title))”" }.joined(separator: ", ") }
        let target: HostChat
        switch AgentRefs.resolveID(ref, chats: shown.values.map { (id: $0.id, title: $0.title) }) {
        case .chat(let found):
            guard let found = shown[found] else { return refuseLine(hc, "asked", "\(ref) is closed") }
            target = found
        case .itself: return refuseLine(hc, "asked", "a chat doesn't ask itself")
        case .none: return refuseLine(hc, "asked", "\(ref.prefix(40)) is closed")
        case .byTitle(let ids): return refuseLine(hc, "asked", "ask takes an id, never a title: " + named(ids))
        case .ambiguous(let ids): return refuseLine(hc, "asked", "several chats have that short id, give the full one: " + named(ids))
        }
        let name = Self.title(target.title)
        guard target !== hc else { return refuseLine(hc, "asked", "a chat doesn't ask itself") }
        guard inReach(target, of: hc) else { return Self.failed(.tier, AgentTools.otherWindowLine(has: tier(hc).rawValue)) }
        guard noFreer(target, than: hc) else {
            let always = rank(target).always && !rank(hc).always
            return refuseLine(hc, "asked", always ? "\(name) was told Always allow and this chat wasn't" : "\(name)'s mode lets it do more on its own than this chat's")
        }
        if let open = askLedger.answering(hc.id) {
            return refuseLine(hc, "asked", "this chat is answering \(shownName(open.asker))'s ask, so it asks no one until it has (one hop)")
        }
        let sameWindow = Self.standard(target.record.folder) == Self.standard(hc.record.folder)
        let needs: AgentTier = sameWindow ? .own : .drive
        if tier(target) < needs { return refuseLine(hc, "asked", "\(name) isn't at \(AgentTools.tierName(needs.rawValue)) or above") }
        if let free = boxArsenal.asks[hc.id]?.nextFree() {
            return refuseLine(hc, "asked", "\(Self.asksPerHour) asks an hour at most: " + ArsenalRules.freesUp(free))
        }
        let now = SendWhen.of(args.when, else: .queue) == .now
        let ask = askLedger.open(asker: hc.id, target: target.id, question: question, now: now, turn: hc.chat?.arsenalTurn)
        _ = boxArsenal.asks[hc.id, default: RateLimiter(limit: Self.asksPerHour, per: 3600)].take()
        hc.chat?.note("→ Asked \(name): \(Self.askLine(question))")
        let ends = Date(timeIntervalSince1970: Double(ask.created + HostAskLedger.lifetime) / 1000)
        HostChat.at(ends) { [weak self] in self?.expireAsks() }
        deliverAsks()
        return Self.ok(
            AgentAskSent(
                chat: target.id, ask: ask.id,
                message: "Asked “\(name)” (ask \(ask.id)): " + (now ? "it goes to it now." : "it goes as its next message once its work ends.")
                    + " The answer comes to kore_wait with ask \(ask.id), and as a line in this chat; an ask ends after \(HostAskLedger.lifetime / 60_000) min."))
    }

    static func askLine(_ text: String, max: Int = 160) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > max ? String(flat.prefix(max - 1)) + "…" : flat
    }

    func askNote(_ ask: ChatAsk) -> String {
        "Kore note: the message after this is an Arsenal ask from the chat “\(shownName(ask.asker))” (\(AgentRefs.short(ask.asker))), ask \(ask.id). "
            + "Answer it with kore_reply (ask \(ask.id), your answer as text, and path: a file in this chat's folder if one helps); "
            + "the answer goes back to that chat. Until you answer, this chat can't ask another chat (one hop). "
            + "It expires \(HostAskLedger.lifetime / 60_000) minutes after it was asked."
    }

    func deliverAsks() {
        guard asksHere else { return }
        expireAsks()
        var busy = Set<String>()
        for ask in askLedger.asks.filter({ $0.open && !$0.delivered }).sorted(by: { $0.created < $1.created }) {
            let asker = chat(ask.asker)
            guard let target = chat(ask.target) else {
                if askLedger.end(ask.id, .gone) != nil { asker?.chat?.note("⊘ No answer: \(shownName(ask.target)) closed before the ask reached it") }
                tellAsk(ask.id)
                continue
            }
            guard !busy.contains(target.id) else { continue }
            busy.insert(target.id)
            if ask.now != true, let chat = target.chat, !chat.workEnded || chat.heldCount > 0 { continue }
            guard let sent = askLedger.deliver(ask.id, allowed: asker.map { mayAsk($0, target) } ?? false) else {
                if askLedger.ask(ask.id)?.ended == .withdrawn {
                    asker?.chat?.note("⊘ Not asked: this chat's Arsenal tier was lowered before the ask reached \(Self.title(target.title))")
                }
                tellAsk(ask.id)
                continue
            }
            guard let chat = live(target) else {
                askLedger.undeliver(sent.id)
                continue
            }
            let ruled = target.isHelper(of: sent.asker)
            chat.note("From \(shownName(sent.asker)) · Arsenal")
            if !chat.sendFromLink(ruled ? HelperRule.applied(sent.question) : sent.question, note: askNote(sent)) { askLedger.undeliver(sent.id) }
        }
    }

    func expireAsks() {
        for ask in askLedger.expireDue() {
            chat(ask.asker)?.chat?.note("⊘ No answer from \(shownName(ask.target)) in \(HostAskLedger.lifetime / 60_000) min")
            tellAsk(ask.id)
        }
    }

    func asksGone(_ chatId: String) {
        for ask in askLedger.gone(chatId) {
            if ask.target == chatId, !ask.delivered { chat(ask.asker)?.chat?.note("⊘ No answer: \(shownName(chatId)) closed before the ask reached it") }
            tellAsk(ask.id)
        }
    }

    func replyAsk(_ hc: HostChat, _ args: AgentArgs) -> Data {
        guard let id = args.ask?.trimmingCharacters(in: .whitespaces).lowercased(), !id.isEmpty,
            let text = args.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.utf8.count <= ArsenalRules.textMax
        else { return Self.failed(.invalid, "Name the ask and say the answer, \(ArsenalRules.textMax / 1024) KiB at most.") }
        if let why = askLedger.answerRefusal(id, from: hc.id, name: shownName) { return refuseLine(hc, "answered", why) }
        guard let ask = askLedger.ask(id) else { return refuseLine(hc, "answered", "no ask has the id \u{201C}\(id.prefix(40))\u{201D}") }
        let askerName = shownName(ask.asker)
        if let asker = chat(ask.asker), !inReach(asker, of: hc) { return Self.failed(.tier, AgentTools.otherWindowLine(has: tier(hc).rawValue)) }
        var file: (name: String, landed: String, path: String)?
        if let path = args.path?.trimmingCharacters(in: .whitespaces), !path.isEmpty {
            guard let asker = chat(ask.asker) else { return refuseLine(hc, "answered", "\(askerName) is closed") }
            if let free = boxArsenal.fetches[hc.id]?.nextFree() {
                return refuseLine(hc, "answered", "\(FetchRules.fetchesPerHour) fetches an hour at most: " + ArsenalRules.freesUp(free))
            }
            switch landFile(path, from: hc.record.folder, roots: [hc.record.folder], into: asker.record.folder, outside: "\(path) isn't in this chat's folder") {
            case .failure(let failed): return refuseLine(hc, "answered", failed.why)
            case .success(let landed):
                _ = boxArsenal.fetches[hc.id, default: RateLimiter(limit: FetchRules.fetchesPerHour, per: 3600)].take()
                file = landed
            }
        }
        if let why = askLedger.answer(id, from: hc.id, text, file: file?.path, name: shownName) { return refuseLine(hc, "answered", why) }
        let with = file.map { ", with \($0.name) → \(FetchRules.inbox)/\($0.landed)" } ?? ""
        chat(ask.asker)?.chat?.note("← \(Self.title(hc.title)) answered\(with)\n\(text)")
        hc.chat?.note("→ Answered \(askerName)" + (file.map { ", with \($0.name)" } ?? ""))
        tellAsk(id)
        deliverAsks()
        return Self.ok(AgentDone(chat: ask.asker, message: "Answered “\(askerName)”" + (file.map { ", with \($0.name)." } ?? ".")))
    }

    func waitAsk(_ hc: HostChat, _ args: AgentArgs) async -> Data {
        let id = (args.ask ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard let ask = askLedger.ask(id), ask.asker == hc.id else { return Self.failed(.noChat, "This chat made no ask with that id.") }
        expireAsks()
        if let ended = askLedger.ask(id), !ended.open { return Self.askWaited(ended, timedOut: false) }
        let seconds = min(max(args.timeout ?? ArsenalRules.waitMax, 1), ArsenalRules.waitMax)
        return await withCheckedContinuation { (done: CheckedContinuation<Data, Never>) in
            let token = UUID()
            boxArsenal.askWaits[id, default: []].append((token, { done.resume(returning: $0) }))
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let at = self.boxArsenal.askWaits[id]?.firstIndex(where: { $0.token == token }) else { return }
                    let wait = self.boxArsenal.askWaits[id]?.remove(at: at)
                    wait?.done(self.askLedger.ask(id).map { Self.askWaited($0, timedOut: true) } ?? Self.failed(.noChat, "This chat made no ask with that id."))
                }
            }
        }
    }

    static func askWaited(_ ask: ChatAsk, timedOut: Bool) -> Data {
        let state = ask.ended.map(\.rawValue) ?? "waiting"
        return ok(AgentAskWaited(ask: ask.id, state: state, answer: ask.answer, file: ask.file, timedOut: timedOut))
    }

    private func tellAsk(_ id: String) {
        guard let ask = askLedger.ask(id), !ask.open else { return }
        for wait in boxArsenal.askWaits.removeValue(forKey: id) ?? [] { wait.done(Self.askWaited(ask, timedOut: false)) }
    }

    func asksCancelled(asker: String, turns: Set<String>) {
        for ask in askLedger.cancel(asker: asker, turns: turns) { tellAsk(ask.id) }
    }
}
