import AgentTools
import Foundation
import KoreUI
import LinkProtocol
import src

@MainActor
package final class ArsenalAsks {
    package static let shared = ArsenalAsks()
    package static let lifetime: TimeInterval = 30 * 60
    static let asksPerHour = 20
    package static let fetchesPerHour = FetchRules.fetchesPerHour

    package var now: () -> Date = Date.init
    var deliverEvery: Duration = .milliseconds(300)

    package enum End: Equatable, Sendable { case answered, expired, gone, cancelled, withdrawn }

    package struct Ask: Equatable, Sendable {
        package let id: String
        package let asker: String
        package let target: String
        let askerName: String
        let targetName: String
        package let question: String
        package let created: Date
        package var turn: String?
        package var delivered = false
        package var ruled = false
        package var now = false
        package var answer: String?
        package var file: String?
        package var ended: End?
        package var open: Bool { ended == nil }
    }

    package private(set) var asks: [String: Ask] = [:]
    private var askBudgets: [String: RateLimiter] = [:]
    private var fetchBudgets: [String: RateLimiter] = [:]
    private var waiters: [String: [@MainActor (Ask) -> Void]] = [:]
    private var delivering: Task<Void, Never>?

    package init() {}

    package func reset() {
        asks = [:]
        askBudgets = [:]
        fetchBudgets = [:]
        waiters = [:]
        delivering?.cancel()
        delivering = nil
    }

    package func answering(_ chat: String) -> Ask? {
        expireDue()
        return asks.values.filter { $0.target == chat && $0.open }.min { $0.created < $1.created }
    }

    func askRefusal(asker: String, target: String, targetName: String, targetTier: AgentTier, sameWindow: Bool = true) -> String? {
        if asker == target { return "a chat doesn't ask itself" }
        if let open = answering(asker) { return "this chat is answering \(open.askerName)'s ask, so it asks no one until it has (one hop)" }
        let needs: AgentTier = sameWindow ? .own : .drive
        if targetTier < needs { return "\(targetName) isn't at \(AgentTools.tierName(needs.rawValue)) or above" }
        if let free = askBudgets[asker]?.nextFree(at: now()) {
            return "\(Self.asksPerHour) asks an hour at most: " + AgentChannel.freesUp(free, now: now())
        }
        return nil
    }

    func replyRefusal(_ id: String, from chat: String) -> String? {
        expireDue()
        guard let ask = asks[id] else { return "no ask has the id \u{201C}\(id.prefix(40))\u{201D}" }
        guard ask.target == chat else { return "that ask is to another chat" }
        switch ask.ended {
        case .answered: return "that ask was answered already"
        case .expired: return "that ask expired (\(Int(Self.lifetime / 60)) min)"
        case .gone: return "\(ask.askerName) is closed"
        case .cancelled: return "\(ask.askerName) rolled back past that ask: it was cancelled"
        case .withdrawn: return "\(ask.askerName)'s Arsenal tier was lowered before that ask reached this chat"
        case nil: return nil
        }
    }

    func fetchRefusal(_ chat: String) -> String? {
        guard let free = fetchBudgets[chat]?.nextFree(at: now()) else { return nil }
        return "\(Self.fetchesPerHour) fetches an hour at most: " + AgentChannel.freesUp(free, now: now())
    }

    func spentFetch(_ chat: String) {
        _ = fetchBudgets[chat, default: RateLimiter(limit: Self.fetchesPerHour, per: 3600)].take(at: now())
    }

    @discardableResult
    package func open(asker: String, askerName: String, target: String, targetName: String, question: String, turn: String? = nil) -> Ask {
        var id = Self.newId()
        while asks[id] != nil { id = Self.newId() }
        var ask = Ask(id: id, asker: asker, target: target, askerName: askerName, targetName: targetName, question: question, created: now())
        ask.turn = turn
        asks[id] = ask
        _ = askBudgets[asker, default: RateLimiter(limit: Self.asksPerHour, per: 3600)].take(at: now())
        return ask
    }

    package func delivered(_ id: String) { asks[id]?.delivered = true }

    @discardableResult
    package func answer(_ id: String, text: String, file: String?) -> Ask? {
        guard var ask = asks[id], ask.open else { return nil }
        ask.answer = text
        ask.file = file
        ask.ended = .answered
        asks[id] = ask
        tell(ask)
        return ask
    }

    @discardableResult
    package func cancel(asker: String, turns: Set<String>) -> [Ask] {
        var ended: [Ask] = []
        for (id, var ask) in asks where ask.open && ask.asker == asker && ask.turn.map(turns.contains) == true {
            ask.ended = .cancelled
            asks[id] = ask
            ended.append(ask)
        }
        for ask in ended { tell(ask) }
        return ended
    }

    static func mayAsk(_ asker: Chat, _ target: Chat) -> Bool {
        let tier = AgentGrants.tier(chat: asker.id.uuidString)
        let sameWindow = AgentReads.workspace(of: asker) === AgentReads.workspace(of: target)
        let needs: AgentTier = !AgentChannel.sameDevice(asker.device, target.device) ? .device : sameWindow ? AgentCommand.ask.tier : .drive
        return tier >= max(needs, AgentCommand.ask.tier)
    }

    private func withdraw(_ id: String) {
        guard var ask = asks[id], ask.open else { return }
        ask.ended = .withdrawn
        asks[id] = ask
        tell(ask)
    }

    package func gone(_ id: String) {
        guard var ask = asks[id], ask.open else { return }
        ask.ended = .gone
        asks[id] = ask
        tell(ask)
    }

    @discardableResult
    func expireDue() -> [Ask] {
        let now = now()
        var ended: [Ask] = []
        for (id, var ask) in asks {
            if ask.open, now.timeIntervalSince(ask.created) >= Self.lifetime {
                ask.ended = .expired
                asks[id] = ask
                ended.append(ask)
            } else if !ask.open, now.timeIntervalSince(ask.created) >= 4 * Self.lifetime {
                asks[id] = nil
            }
        }
        for ask in ended { tell(ask) }
        return ended
    }

    func whenEnded(_ id: String, _ done: @escaping @MainActor (Ask) -> Void) {
        expireDue()
        guard let ask = asks[id] else { return }
        if ask.open { waiters[id, default: []].append(done) } else { done(ask) }
    }

    private func tell(_ ask: Ask) {
        for waiter in waiters.removeValue(forKey: ask.id) ?? [] { waiter(ask) }
    }

    private static func newId() -> String { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased() }

    static func note(_ ask: Ask, askerShort: String) -> String {
        "Kore note: the message after this is an Arsenal ask from the chat “\(ask.askerName)” (\(askerShort)), ask \(ask.id). "
            + "Answer it with kore_reply (ask \(ask.id), your answer as text, and path: a file in this chat's folder if one helps); "
            + "the answer goes back to that chat. Until you answer, this chat can't ask another chat (one hop). "
            + "It expires \(Int(Self.lifetime / 60)) minutes after it was asked."
    }

    static func line(_ text: String, max: Int = 160) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > max ? String(flat.prefix(max - 1)) + "…" : flat
    }

    package func ask(_ asker: Chat, _ target: Chat, question: String, rule: Bool = false, now: Bool = false) -> Ask {
        var ask = open(
            asker: asker.id.uuidString, askerName: AgentReads.title(asker.title), target: target.id.uuidString,
            targetName: AgentReads.title(target.title), question: question, turn: asker.arsenalTurn)
        if rule {
            ask.ruled = true
            asks[ask.id]?.ruled = true
        }
        if now {
            ask.now = true
            asks[ask.id]?.now = true
        }
        asker.note("→ Asked \(ask.targetName): \(Self.line(question))")
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.lifetime + 1) { [weak self] in
            MainActor.assumeIsolated { self?.expireNoticed() }
        }
        deliverHeld()
        return ask
    }

    func deliverHeld() {
        expireNoticed()
        let held = asks.values.filter { $0.open && !$0.delivered }.sorted { $0.created < $1.created }
        guard !held.isEmpty else {
            delivering?.cancel()
            delivering = nil
            return
        }
        let chats = AgentReads.chatsByID()
        var busy = Set<String>()
        for ask in held {
            guard let target = chats[ask.target] else {
                gone(ask.id)
                chats[ask.asker]?.note("⊘ No answer: \(ask.targetName) closed before the ask reached it")
                continue
            }
            if let asker = chats[ask.asker], !Self.mayAsk(asker, target) {
                withdraw(ask.id)
                asker.note("⊘ Not asked: this chat's Arsenal tier was lowered before the ask reached \(ask.targetName)")
                continue
            }
            guard !busy.contains(ask.target), target.heldLine == nil, ask.now || (target.workEnded && target.heldCount == 0) else {
                busy.insert(ask.target)
                continue
            }
            target.note("From \(ask.askerName) · Arsenal")
            if target.sendFromLink(ask.ruled ? HelperRule.applied(ask.question) : ask.question, note: Self.note(ask, askerShort: AgentReads.short(ask.asker))) {
                delivered(ask.id)
            }
            busy.insert(ask.target)
        }
        guard delivering == nil, asks.values.contains(where: { $0.open && !$0.delivered }) else { return }
        delivering = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: self.deliverEvery)
                guard !Task.isCancelled else { return }
                self.delivering = nil
                self.deliverHeld()
                if self.delivering == nil || !self.asks.values.contains(where: { $0.open && !$0.delivered }) { return }
            }
        }
    }

    private func expireNoticed() {
        let chats = AgentReads.chatsByID()
        for ask in expireDue() {
            chats[ask.asker]?.note("⊘ No answer from \(ask.targetName) in \(Int(Self.lifetime / 60)) min")
        }
    }

    package func answered(_ ask: Ask, file: FileName? = nil) {
        let chats = AgentReads.chatsByID()
        let with = file.map { ", with \($0.name) → \($0.where)" } ?? ""
        chats[ask.asker]?.note("← \(ask.targetName) answered\(with)\n\(ask.answer ?? "")")
        chats[ask.target]?.note("→ Answered \(ask.askerName)" + (file.map { ", with \($0.name)" } ?? ""))
    }

    package struct FileName: Sendable {
        package let name: String
        package let `where`: String
        package init(name: String, where place: String) {
            self.name = name
            self.where = place
        }
    }
}
