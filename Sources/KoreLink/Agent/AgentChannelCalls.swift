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

/// Chat to chat on the channel (`AgentTools` AgentCalls): ask, reply, fetch, and waiting on an ask.
extension AgentChannel {
    // MARK: Chat to chat

    /// Why a chat named for an ask names none.
    private struct RefWhy: Error {
        let text: String
        init(_ text: String) { self.text = text }
    }

    /// A chat named by its id only, as close names one; why not (for "Not asked: ") otherwise.
    private func byID(_ ref: String?, _ client: Client) -> Result<Chat, RefWhy> {
        guard let ref, !ref.isEmpty, ref.utf8.count <= 128 else { return .failure(RefWhy("name the chat by its short id (kore ls) or its full id")) }
        let chats = Dictionary(AgentReads.readable(own: client.chat).map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        let named = { (ids: [String]) in ids.compactMap { chats[$0] }.map { "\(AgentReads.short($0.id.uuidString)) “\(AgentReads.title($0.title))”" }.joined(separator: ", ") }
        switch AgentRefs.resolveID(ref, chats: chats.values.map { (id: $0.id.uuidString, title: $0.title) }) {
        case .chat(let found): return chats[found].map(Result.success) ?? .failure(RefWhy("\(ref) is closed"))
        case .itself: return .failure(RefWhy("a chat doesn't ask itself"))
        case .none: return .failure(RefWhy("\(ref.prefix(40)) is closed"))
        case .byTitle(let ids): return .failure(RefWhy("ask takes an id, never a title: " + named(ids)))
        case .ambiguous(let ids): return .failure(RefWhy("several chats have that short id, give the full one: " + named(ids)))
        }
    }

    /// A refusal the asker's chat shows as a line, in the same words the agent reads.
    private func refuseLine(_ chat: Chat?, _ client: Client, _ id: String, _ what: String, _ why: String) {
        let text = "Not \(what): \(why)"
        chat?.note("⊘ " + text)
        fail(client, id, .refused, text)
    }

    /// `chat.ask`: a question to another Workspace chat, by its id, sent once it's idle
    /// (`ArsenalAsks`). Answers with the ask's id at once; the answer comes to `chat.wait`. A box's
    /// chat asks a Mac's as a Mac's asks a box's (the owner, 2026-11-19): a message, as `chat.send`
    /// sends one; only a fetch from another device needs Device.
    func askChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let asker = callerChat(client) else {
            fail(client, id, .noWindow, "Only a chat in Kore asks another.")
            return nil
        }
        guard let question = args.text?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty, question.utf8.count <= Self.textMax else {
            fail(client, id, .invalid, "Say the question, \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        if MessageSender.serviceLed(question) {
            fail(client, id, .refused, Chat.serviceLedRefusal.message)
            return nil
        }
        let target: Chat
        switch byID(args.chat, client) {
        case .failure(let why):
            refuseLine(asker, client, id, "asked", why.text)
            return nil
        case .success(let chat): target = chat
        }
        let targetId = target.id.uuidString
        let name = AgentReads.title(target.title)
        if target === asker {
            refuseLine(asker, client, id, "asked", "a chat doesn't ask itself")
            return targetId
        }
        // Another window's chat: Workspace's to ask.
        guard inReach(target, of: asker, client) else {
            fail(client, id, .tier, AgentTools.otherWindowLine(has: tier(client).rawValue))
            return targetId
        }
        guard onDevice(target, of: asker, client, id) else { return targetId }
        guard target.noFreer(than: asker) else {
            let always = target.alwaysAllowed && !asker.alwaysAllowed
            refuseLine(asker, client, id, "asked", always ? "\(name) was told Always allow and this chat wasn't" : "\(name)'s mode lets it do more on its own than this chat's")
            return targetId
        }
        let shared = ArsenalAsks.shared
        if let why = shared.askRefusal(
            asker: asker.id.uuidString, target: targetId, targetName: name, targetTier: AgentGrants.tier(chat: targetId),
            sameWindow: AgentReads.workspace(of: target) === AgentReads.workspace(of: asker)) {
            refuseLine(asker, client, id, "asked", why)
            return targetId
        }
        // A chat it opened reads the helper's ground rule first.
        let now = Self.when(args) == .now
        let ask = shared.ask(asker, target, question: question, rule: target.isHelper(of: Workspace.openerKey(asker)), now: now)
        send(client, AgentResult(id: id, ok: true, data: AgentAskSent(
            chat: targetId, ask: ask.id,
            message: "Asked “\(name)” (ask \(ask.id)): " + (now ? "it goes to it now." : "it goes as its next message once its work ends.") + " The answer comes to kore_wait with ask \(ask.id), and as a line in this chat; an ask ends after \(Int(ArsenalAsks.lifetime / 60)) min.")))
        return targetId
    }

    /// `chat.reply`: the answer to an ask this chat was asked, with a file from its own folder if
    /// given (fetch's rules), into the asker's inbox.
    func replyAsk(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let replier = callerChat(client), let home = AgentReads.workspace(of: replier) else {
            fail(client, id, .noWindow, "Only a chat in Kore answers an ask.")
            return nil
        }
        guard let askId = args.ask?.trimmingCharacters(in: .whitespaces).lowercased(), !askId.isEmpty,
            let text = args.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.utf8.count <= Self.textMax
        else {
            fail(client, id, .invalid, "Name the ask and say the answer, \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        let shared = ArsenalAsks.shared
        if let why = shared.replyRefusal(askId, from: replier.id.uuidString) {
            refuseLine(replier, client, id, "answered", why)
            return nil
        }
        guard let ask = shared.asks[askId] else { return nil }
        // An asker in another window: Workspace's to answer.
        if let asker = AgentReads.chatsByID()[ask.asker], !inReach(asker, of: replier, client) {
            fail(client, id, .tier, AgentTools.otherWindowLine(has: tier(client).rawValue))
            return ask.asker
        }
        guard let path = args.path, !path.isEmpty else {
            if let done = shared.answer(askId, text: text, file: nil) {
                shared.answered(done)
            }
            send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: ask.asker, message: "Answered “\(ask.askerName)”.")))
            return ask.asker
        }
        guard let asker = AgentReads.chatsByID()[ask.asker], let window = AgentReads.workspace(of: asker) else {
            refuseLine(replier, client, id, "answered", "\(ask.askerName) is closed")
            return ask.asker
        }
        // The answer's text goes back whatever the device (the asker had Device to ask); a file
        // to another device needs the replier at Device too.
        guard onDevice(asker, of: replier, client, id) else { return ask.asker }
        if let why = shared.fetchRefusal(replier.id.uuidString) {
            refuseLine(replier, client, id, "answered", why)
            return ask.asker
        }
        let own = home.arsenalPlace
        let source: FilePlace
        switch ArsenalFetch.place(path, base: own, names: Workspace.arsenalBoxNames()) {
        case .failure(let refusal):
            refuseLine(replier, client, id, "answered", refusal.line)
            return ask.asker
        case .success(let place): source = place
        }
        let inbox = window.arsenalInbox
        let held = Workspace.arsenalBoxes(Set([source.alias, inbox.alias].compactMap { $0 }))
        Task { @MainActor [weak self, weak client] in
            // Its own folder only, on its own device.
            let roots = source.alias == own.alias ? [own.path] : []
            let result = await ArsenalFetch.run(source, roots: roots, into: inbox, boxes: held.boxes, acrossDevices: true)
            held.release()
            guard let self, let client else { return }
            switch result {
            case .failure(let refusal):
                self.refuseLine(replier, client, id, "answered", refusal.line)
            case .success(let landed):
                shared.spentFetch(replier.id.uuidString)
                guard let done = shared.answer(askId, text: text, file: landed.path) else {
                    return self.refuseLine(replier, client, id, "answered", shared.replyRefusal(askId, from: replier.id.uuidString) ?? "that ask ended")
                }
                shared.answered(done, file: .init(name: landed.name, where: ArsenalFetch.inbox + "/" + landed.name))
                self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: ask.asker, message: "Answered “\(ask.askerName)”, with \(landed.name).")))
            }
        }
        return ask.asker
    }

    /// `file.fetch`: one file from a folder a Kore window has open, on this Mac or a box, into
    /// this chat's `.kore/inbox/` (`ArsenalFetch`); from another device than the chat's, at Device
    /// only.
    func fetchFile(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let asker = callerChat(client), let window = AgentReads.workspace(of: asker) else {
            fail(client, id, .noWindow, "Only a chat in Kore fetches, into its own folder.")
            return nil
        }
        guard let path = args.path, !path.isEmpty, path.utf8.count <= 4096 else {
            fail(client, id, .invalid, "Name the file: device:path, or a path on this chat's device.")
            return nil
        }
        let shared = ArsenalAsks.shared
        if let why = shared.fetchRefusal(asker.id.uuidString) {
            refuseLine(asker, client, id, "fetched", why)
            return nil
        }
        let inbox = window.arsenalInbox
        let source: FilePlace
        switch ArsenalFetch.place(path, base: window.arsenalPlace, names: Workspace.arsenalBoxNames()) {
        case .failure(let refusal):
            refuseLine(asker, client, id, "fetched", refusal.line)
            return nil
        case .success(let place): source = Workspace.arsenalAbsolute(place)
        }
        // Window: its own window's folder only; Workspace: any open folder on its device.
        if tier(client) < .drive, !window.arsenalHolds(source) {
            fail(client, id, .tier, "A file outside this chat's window's folder needs Arsenal's \(AgentTools.tierName("drive")) tier; this chat has \(AgentTools.tierName(tier(client).rawValue)). " + AgentTools.howLine)
            return nil
        }
        let held = Workspace.arsenalBoxes(Set([source.alias, inbox.alias].compactMap { $0 }))
        let roots = Workspace.arsenalRoots(on: source.alias)
        let across = tier(client) >= .device
        Task { @MainActor [weak self, weak client] in
            let result = await ArsenalFetch.run(source, roots: roots, into: inbox, boxes: held.boxes, acrossDevices: across)
            held.release()
            guard let self, let client else { return }
            switch result {
            case .failure(let refusal):
                self.refuseLine(asker, client, id, "fetched", refusal.line)
            case .success(let landed):
                shared.spentFetch(asker.id.uuidString)
                let line = "Fetched \(source.name) from \(source.device) → \(ArsenalFetch.inbox)/\(landed.name)"
                asker.note("↓ " + line)
                self.send(client, AgentResult(id: id, ok: true, data: AgentFetched(file: landed.path, message: line + ".")))
            }
        }
        return nil
    }

    /// `chat.wait` on an ask this chat made: its answer once it comes (or `timeout`), or how it ended.
    func waitAsk(_ askId: String, _ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        let askId = askId.trimmingCharacters(in: .whitespaces).lowercased()
        guard let ask = ArsenalAsks.shared.asks[askId], ask.asker == client.chat else {
            fail(client, id, .noChat, "This chat made no ask with that id.")
            return nil
        }
        final class Once { var sent = false }
        let once = Once()
        let reply = { [weak self, weak client] (ask: ArsenalAsks.Ask, timedOut: Bool) in
            guard let self, let client, !once.sent else { return }
            once.sent = true
            let state = switch ask.ended {
            case .answered: "answered"
            case .expired: "expired"
            case .gone: "gone"
            case .cancelled: "cancelled"
            case .withdrawn: "withdrawn"
            case nil: "waiting"
            }
            self.send(client, AgentResult(id: id, ok: true, data: AgentAskWaited(ask: ask.id, state: state, answer: ask.answer, file: ask.file, timedOut: timedOut)))
        }
        ArsenalAsks.shared.whenEnded(askId) { reply($0, false) }
        guard !once.sent else { return ask.target }
        let seconds = min(max(args.timeout ?? Self.waitMax, 1), Self.waitMax)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) {
            MainActor.assumeIsolated {
                if let now = ArsenalAsks.shared.asks[askId] { reply(now, true) }
            }
        }
        return ask.target
    }
}
