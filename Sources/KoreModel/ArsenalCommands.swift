import AgentTools
import Foundation
import LinkProtocol
import src

/// What a command's answer is, before a host puts it on its line.
package enum ArsenalAnswer {
    case ok(ArsenalOK)
    case failed(AgentCode, String)

    package static func data(_ value: some Encodable & Sendable) -> Self { .ok(ArsenalOK(value)) }

    package static func done(_ outcome: Result<String, ArsenalRefusal>, chat id: String) -> Self {
        switch outcome {
        case .success(let message): .data(AgentDone(chat: id, message: message))
        case .failure(let refusal): .failed(.refused, refusal.message)
        }
    }

    /// The result line, as a caller reads it.
    package func result(id: String) -> Data {
        switch self {
        case .ok(let value): ArsenalRules.encode(AgentResult(id: id, ok: true, data: value))
        case .failed(let code, let message): ArsenalRules.encode(AgentResult<AgentEmpty>(id: id, ok: false, code: code, message: message))
        }
    }
}

/// A result's data, whatever command made it.
package struct ArsenalOK: Encodable, Sendable {
    let value: any Encodable & Sendable
    package init(_ value: any Encodable & Sendable) { self.value = value }
    package func encode(to encoder: any Encoder) throws { try value.encode(to: encoder) }
}

/// A refusal a lookup or a check gives, as the caller reads it.
package struct ArsenalFailure: Error {
    package let code: AgentCode
    package let message: String
    package init(_ code: AgentCode, _ message: String) { (self.code, self.message) = (code, message) }
    package var answer: ArsenalAnswer { .failed(code, message) }
}

/// The commands a host answers from its own model: they make, move, open or close chats,
/// windows, files, reminders and asks. Each host's switch over this has no `default:`.
package enum ArsenalOwnCommand: String, CaseIterable, Sendable {
    case new, fork, open, send, wait, history, close, archive, unarchive, closeWindow, ask, reply, fetch, arrange
    case remind, unremind, reminders, follow, unfollow, showTab

    package init?(command: String) {
        guard let found = Self.allCases.first(where: { $0.command.name == command }) else { return nil }
        self = found
    }

    package var command: AgentCommand {
        switch self {
        case .new: .new
        case .fork: .fork
        case .open: .open
        case .send: .send
        case .wait: .wait
        case .history: .history
        case .close: .close
        case .archive: .archive
        case .unarchive: .unarchive
        case .closeWindow: .closeWindow
        case .ask: .ask
        case .reply: .reply
        case .fetch: .fetch
        case .arrange: .arrange
        case .remind: .remind
        case .unremind: .unremind
        case .reminders: .reminders
        case .follow: .follow
        case .unfollow: .unfollow
        case .showTab: .showTab
        }
    }
}

/// A place Arsenal's commands run: the Mac (`AgentChannel`) or a box (`HostDaemon`). The commands
/// are written once (`ArsenalCommands`); a host gives its chats, its reach and its effects.
@MainActor
package protocol ArsenalHost: AnyObject {
    /// One call: who asks, and where its answer goes.
    associatedtype Call
    /// One of the host's chats.
    associatedtype Target: AnyObject
    /// What a lookup is narrowed to: a window on the Mac, a folder on a box.
    associatedtype Scope

    func tier(_ call: Call) -> AgentTier
    func callerInfo(_ call: Call) -> AgentCallerInfo
    /// The caller's chat, when it's one of the host's.
    func callerChat(_ call: Call) -> Chat?
    func callerID(_ call: Call) -> String?

    func id(_ target: Target) -> String
    /// The target's chat as it runs now (none for a box chat asleep).
    func chat(_ target: Target) -> Chat?
    /// The chats the caller may read.
    func readable(_ call: Call) -> [Target]
    /// The chats `ref` names among those the caller may read, and those it looked among.
    func lookup(_ ref: String, _ call: Call, in scope: Scope?) -> (found: AgentRefs.Found, chats: [String: Target])
    func title(_ target: Target) -> String

    /// Window reaches it: in the caller's own window; Workspace and up, any.
    func inReach(_ target: Target, _ call: Call) -> Bool
    /// On the caller's device.
    func sameDevice(_ target: Target, _ call: Call) -> Bool
    /// Its mode is at or below the caller's (`Chat.noFreer(than:)`), and why not.
    func noFreer(_ target: Target, _ call: Call) -> Bool
    func freerLine(_ target: Target, _ call: Call) -> String
    /// Why nothing changes it now (a box chat on its way out), if so.
    func held(_ target: Target) -> String?

    func listed(_ call: Call, window: String?) -> Result<AgentChats, ArsenalFailure>
    func cards(_ target: Target) -> [AgentCard]
    func detail(_ target: Target, _ call: Call) -> AgentChatDetail
    func rows(_ target: Target, last: Int?, before: String?) -> AgentRows
    /// After a read: what the host does when a chat is read from afar.
    func didRead(_ target: Target, _ call: Call)

    /// The chat a change runs on, started if it sleeps.
    func woken(_ target: Target) -> Result<Chat, ArsenalFailure>
    func rename(_ target: Target, to value: String) -> Result<String, ArsenalRefusal>
    /// After a change to its chat: what the host keeps of it.
    func changed(_ target: Target, _ chat: Chat, _ command: AgentCommand)
    /// Stops its turn; whether one was running.
    func stop(_ target: Target) -> Bool
    /// After a card on it was answered.
    func answered(_ target: Target)
}

/// How a command ended: answered here, or one of the host's own.
package enum ArsenalRan {
    case answer(ArsenalAnswer, target: String?)
    case own(ArsenalOwnCommand)
}

/// Arsenal's commands, once for every host (the owner: "I want that parity").
@MainActor
package enum ArsenalCommands {
    package static func run<H: ArsenalHost>(_ host: H, _ call: H.Call, _ name: String, _ args: AgentArgs) -> ArsenalRan {
        if let own = ArsenalOwnCommand(command: name) { return .own(own) }
        switch name {
        case AgentCommand.whoami.name:
            return .answer(.data(AgentWhoami(caller: host.callerInfo(call), tier: host.tier(call))), target: nil)
        case AgentCommand.caps.name:
            let tier = host.tier(call)
            return .answer(.data(AgentCaps(tier: tier, commands: AgentCommand.allowed(tier).map(\.name))), target: nil)
        case AgentCommand.chats.name:
            switch host.listed(call, window: args.window) {
            case .success(let chats): return .answer(.data(chats), target: nil)
            case .failure(let failure): return .answer(failure.answer, target: nil)
            }
        case AgentCommand.cards.name:
            guard args.chat != nil else { return .answer(.data(AgentCards(cards: host.readable(call).flatMap(host.cards))), target: nil) }
            return on(host, resolve(host, args.chat, call)) { .data(AgentCards(cards: host.cards($0))) }
        case AgentCommand.show.name:
            return on(host, resolve(host, args.chat, call)) { .data(host.detail($0, call)) }
        case AgentCommand.read.name:
            return on(host, resolve(host, args.chat, call)) { target in
                defer { host.didRead(target, call) }
                return .data(host.rows(target, last: args.last, before: args.before))
            }
        case AgentCommand.options.name, AgentCommand.rename.name, AgentCommand.model.name, AgentCommand.effort.name,
            AgentCommand.mode.name, AgentCommand.fast.name, AgentCommand.planAllow.name, AgentCommand.compact.name, AgentCommand.autoCompact.name:
            return change(host, call, name, args)
        case AgentCommand.stop.name:
            return on(host, other(host, args.chat, call, takesAway: true)) { target in
                let running = host.stop(target)
                return .data(AgentDone(chat: host.id(target), message: running ? "Stopped." : "Nothing was running."))
            }
        case AgentCommand.answer.name:
            return on(host, other(host, args.chat, call)) { answer(host, call, $0, args) }
        default:
            return .answer(.failed(.unknownCommand, ArsenalRules.message(.unknownCommand)), target: nil)
        }
    }

    private static func on<H: ArsenalHost>(_ host: H, _ found: Result<H.Target, ArsenalFailure>, _ then: (H.Target) -> ArsenalAnswer) -> ArsenalRan {
        switch found {
        case .failure(let failure): .answer(failure.answer, target: nil)
        case .success(let target): .answer(then(target), target: host.id(target))
        }
    }

    // MARK: Changes

    /// Options, a name, a model, an effort, a mode, Fast, Allow commands in Plan, a compaction
    /// and the auto-compact point: the caller's own chat, or one it drives.
    static func change<H: ArsenalHost>(_ host: H, _ call: H.Call, _ name: String, _ args: AgentArgs) -> ArsenalRan {
        // A lower mode takes power away: it reaches a chat freer than the caller too, a raise
        // never. So does Allow commands in Plan off.
        let takesAway = name == AgentCommand.mode.name || (name == AgentCommand.planAllow.name && args.on == false)
        let target: H.Target
        switch changeable(host, args.chat, call, takesAway: takesAway) {
        case .failure(let failure): return .answer(failure.answer, target: nil)
        case .success(let found): target = found
        }
        let id = host.id(target)
        func answer(_ answer: ArsenalAnswer) -> ArsenalRan { .answer(answer, target: id) }
        if name == AgentCommand.rename.name {
            guard let value = args.to, !value.isEmpty, value.utf8.count <= 1024 else { return answer(.failed(.invalid, "Say what to set it to.")) }
            return answer(.done(host.rename(target, to: value), chat: id))
        }
        if let held = host.held(target) { return answer(.failed(.refused, held)) }
        let chat: Chat
        switch host.woken(target) {
        case .failure(let failure): return answer(failure.answer)
        case .success(let live): chat = live
        }
        let command = AgentCommand.all.first { $0.name == name } ?? .options
        defer { host.changed(target, chat, command) }
        let mine = host.callerID(call) == id
        let caller = mine ? nil : host.callerChat(call)
        switch name {
        case AgentCommand.options.name:
            let o = chat.arsenalOptions(under: caller)
            return answer(.data(AgentOptions(
                chat: id, models: o.models.map { .init(id: $0.id, name: $0.name, efforts: $0.efforts) }, model: o.model, effort: o.effort,
                modes: o.modes.map { .init(id: $0.id, label: $0.label, allowed: $0.allowed) }, mode: o.mode, fast: o.fast)))
        case AgentCommand.fast.name:
            guard let on = args.on else { return answer(.failed(.invalid, "Say on or off.")) }
            return answer(.done(chat.arsenalFast(on), chat: id))
        case AgentCommand.planAllow.name:
            guard let on = args.on else { return answer(.failed(.invalid, "Say on or off.")) }
            return answer(.done(chat.arsenalPlanAllow(on, under: caller), chat: id))
        case AgentCommand.compact.name:
            return answer(.done(chat.arsenalCompact(), chat: id))
        case AgentCommand.autoCompact.name:
            guard let point = args.point, !point.isEmpty, point.utf8.count <= 16 else { return answer(.failed(.invalid, "Say a point: 50, 60, 70, 80, 90 or off.")) }
            return answer(.done(chat.arsenalAutoCompact(point), chat: id))
        default:
            guard let value = args.to, !value.isEmpty, value.utf8.count <= 1024 else { return answer(.failed(.invalid, "Say what to set it to.")) }
            if name == AgentCommand.mode.name, !mine, !host.noFreer(target, call), !chat.arsenalLowers(to: value) {
                return answer(.failed(.notOwn, host.freerLine(target, call)))
            }
            let outcome = switch name {
            case AgentCommand.model.name: chat.arsenalModel(value)
            case AgentCommand.effort.name: chat.arsenalEffort(value)
            default: chat.arsenalMode(value, under: caller)
            }
            return answer(.done(outcome, chat: id))
        }
    }

    // MARK: Cards

    /// A card answered by the caller's agent: every answer path goes through
    /// `Chat.arsenalAnswer`, which refuses a critical removal, a run card with no command and a
    /// wildcard Always rule from an agent, on every host (FC1-1).
    static func answer<H: ArsenalHost>(_ host: H, _ call: H.Call, _ target: H.Target, _ args: AgentArgs) -> ArsenalAnswer {
        let answers = args.answers ?? []
        guard let card = args.card, card.utf8.count <= 256, answers.allSatisfy({ $0.utf8.count <= 4096 }), answers.count <= 16 else {
            return .failed(.invalid, "Name the card, and give an answer per question or deny.")
        }
        guard let chat = host.chat(target) else { return .failed(.refused, "That card was answered or withdrawn.") }
        let outcome = chat.arsenalAnswer(
            card, answers, deny: args.deny ?? false, allow: args.allow ?? false, always: args.always ?? false, by: host.callerChat(call),
            tier: ArsenalTier(rawValue: host.tier(call).rawValue))
        host.answered(target)
        return .done(outcome, chat: host.id(target))
    }

    // MARK: Which chat

    /// The chat `ref` names among those the caller may read (narrowed to `scope`), or why none.
    package static func resolve<H: ArsenalHost>(_ host: H, _ ref: String?, _ call: H.Call, in scope: H.Scope? = nil) -> Result<H.Target, ArsenalFailure> {
        guard let ref, !ref.isEmpty else { return .failure(.init(.noChat, "Name a chat: its title, its short id, or . for this one.")) }
        let (found, chats) = host.lookup(ref, call, in: scope)
        switch found {
        case .chat(let found):
            return chats[found].map(Result.success) ?? .failure(.init(.noChat, "That chat isn't open in Kore."))
        case .none:
            return .failure(.init(.noChat, "No open chat matches \u{201C}\(ref)\u{201D}."))
        case .notInChat:
            return .failure(.init(.noChat, "This caller isn't in a Kore chat, so . names none."))
        case .ambiguous(let ids):
            let names = ids.compactMap { chats[$0] }.map { "\(AgentRefs.short(host.id($0))) \(host.title($0))" }
            return .failure(.init(.ambiguous, "Several chats match: " + names.joined(separator: ", ")))
        }
    }

    /// The chat a change names (`.` when none is named): the caller's own, or one it drives.
    package static func changeable<H: ArsenalHost>(_ host: H, _ ref: String?, _ call: H.Call, takesAway: Bool = false) -> Result<H.Target, ArsenalFailure> {
        resolve(host, ref ?? ".", call).flatMap { (target) -> Result<H.Target, ArsenalFailure> in
            host.callerID(call) == host.id(target) ? .success(target) : drivable(host, target, call, takesAway: takesAway)
        }
    }

    /// A chat other than the caller's own, that it drives: a message, a stop or an answer to
    /// itself would come from inside its own turn.
    package static func other<H: ArsenalHost>(_ host: H, _ ref: String?, _ call: H.Call, in scope: H.Scope? = nil, takesAway: Bool = false) -> Result<H.Target, ArsenalFailure> {
        resolve(host, ref, call, in: scope).flatMap { (target) -> Result<H.Target, ArsenalFailure> in otherThan(host, target, call, takesAway: takesAway) }
    }

    /// `target` when it isn't the caller's own and the caller drives it.
    package static func otherThan<H: ArsenalHost>(_ host: H, _ target: H.Target, _ call: H.Call, takesAway: Bool = false) -> Result<H.Target, ArsenalFailure> {
        guard host.callerID(call) != host.id(target) else { return .failure(.init(.refused, "Not this chat: it's the one asking.")) }
        return drivable(host, target, call, takesAway: takesAway).flatMap { (target) -> Result<H.Target, ArsenalFailure> in
            if let held = host.held(target) { return .failure(ArsenalFailure(.refused, held)) }
            return .success(target)
        }
    }

    /// Window (`own`) reaches a chat in its own window, Workspace (`drive`) any it can read, each
    /// whose mode is at or below its own; another device's chat needs Device. `takesAway`: a
    /// stop, a close or a lower mode reaches a freer chat too (the owner, 2026-11-28).
    package static func drivable<H: ArsenalHost>(_ host: H, _ target: H.Target, _ call: H.Call, takesAway: Bool = false) -> Result<H.Target, ArsenalFailure> {
        let tier = host.tier(call)
        guard tier >= .own, host.callerID(call) != nil else {
            return .failure(.init(.tier, AgentTools.tierLine("chat.send", has: tier.rawValue)))
        }
        guard host.inReach(target, call) else { return .failure(.init(.tier, AgentTools.otherWindowLine(has: tier.rawValue))) }
        guard tier >= .device || host.sameDevice(target, call) else { return .failure(.init(.tier, AgentTools.otherDeviceLine(has: tier.rawValue))) }
        guard takesAway || host.noFreer(target, call) else { return .failure(.init(.notOwn, host.freerLine(target, call))) }
        return .success(target)
    }

    /// The chat a reminder is for: the caller's own (any tier), or another it drives.
    package static func remindable<H: ArsenalHost>(_ host: H, _ ref: String?, _ call: H.Call) -> Result<H.Target, ArsenalFailure> {
        resolve(host, ref ?? ".", call).flatMap { (target) -> Result<H.Target, ArsenalFailure> in
            if host.callerID(call) == host.id(target) { return .success(target) }
            let tier = host.tier(call)
            guard tier >= .own else {
                return .failure(.init(.tier, "Another chat's reminder needs Arsenal's \(AgentTools.tierName("own")) tier; this chat has \(AgentTools.tierName(tier.rawValue)). " + AgentTools.howLine))
            }
            return drivable(host, target, call)
        }
    }
}
