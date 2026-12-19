import AgentTools
import Foundation
import LinkProtocol
import src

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

    package func result(id: String) -> Data {
        switch self {
        case .ok(let value): ArsenalRules.encode(AgentResult(id: id, ok: true, data: value))
        case .failed(let code, let message): ArsenalRules.encode(AgentResult<AgentEmpty>(id: id, ok: false, code: code, message: message))
        }
    }
}

package struct ArsenalOK: Encodable, Sendable {
    let value: any Encodable & Sendable
    package init(_ value: any Encodable & Sendable) { self.value = value }
    package func encode(to encoder: any Encoder) throws { try value.encode(to: encoder) }
}

package struct ArsenalFailure: Error {
    package let code: AgentCode
    package let message: String
    package init(_ code: AgentCode, _ message: String) { (self.code, self.message) = (code, message) }
    package var answer: ArsenalAnswer { .failed(code, message) }
}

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

@MainActor
package protocol ArsenalHost: AnyObject {
    associatedtype Call
    associatedtype Target: AnyObject
    associatedtype Scope

    func tier(_ call: Call) -> AgentTier
    func callerInfo(_ call: Call) -> AgentCallerInfo
    func callerChat(_ call: Call) -> Chat?
    func callerID(_ call: Call) -> String?

    func id(_ target: Target) -> String
    func chat(_ target: Target) -> Chat?
    func readable(_ call: Call) -> [Target]
    func lookup(_ ref: String, _ call: Call, in scope: Scope?) -> (found: AgentRefs.Found, chats: [String: Target])
    func title(_ target: Target) -> String

    func inReach(_ target: Target, _ call: Call) -> Bool
    func sameDevice(_ target: Target, _ call: Call) -> Bool
    func noFreer(_ target: Target, _ call: Call) -> Bool
    func opened(_ target: Target, _ call: Call) -> Bool
    func freerLine(_ target: Target, _ call: Call) -> String
    func held(_ target: Target) -> String?

    func listed(_ call: Call, window: String?) -> Result<AgentChats, ArsenalFailure>
    func cards(_ target: Target) -> [AgentCard]
    func detail(_ target: Target, _ call: Call) -> AgentChatDetail
    func rows(_ target: Target, last: Int?, before: String?) -> AgentRows
    func didRead(_ target: Target, _ call: Call)

    func woken(_ target: Target) -> Result<Chat, ArsenalFailure>
    func rename(_ target: Target, to value: String) -> Result<String, ArsenalRefusal>
    func changed(_ target: Target, _ chat: Chat, _ command: AgentCommand)
    func stop(_ target: Target) -> (running: Bool, kept: Bool)
    func answered(_ target: Target)
}

package enum ArsenalRan {
    case answer(ArsenalAnswer, target: String?)
    case own(ArsenalOwnCommand)
}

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
                let stopped = host.stop(target)
                let said = stopped.running ? "Stopped." : "Nothing was running."
                return .data(AgentDone(chat: host.id(target), message: said))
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

    static func change<H: ArsenalHost>(_ host: H, _ call: H.Call, _ name: String, _ args: AgentArgs) -> ArsenalRan {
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

    static func answer<H: ArsenalHost>(_ host: H, _ call: H.Call, _ target: H.Target, _ args: AgentArgs) -> ArsenalAnswer {
        let answers = args.answers ?? []
        guard let card = args.card, card.utf8.count <= 256, answers.allSatisfy({ $0.utf8.count <= 4096 }), answers.count <= 16 else {
            return .failed(.invalid, "Name the card, and give an answer per question or deny.")
        }
        guard let chat = host.chat(target) else { return .failed(.refused, "That card was answered or withdrawn.") }
        let outcome = chat.arsenalAnswer(
            card, answers, deny: args.deny ?? false, allow: args.allow ?? false, always: args.always ?? false, by: host.callerChat(call), opened: host.opened(target, call),
            tier: ArsenalTier(rawValue: host.tier(call).rawValue))
        host.answered(target)
        return .done(outcome, chat: host.id(target))
    }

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

    package static func changeable<H: ArsenalHost>(_ host: H, _ ref: String?, _ call: H.Call, takesAway: Bool = false) -> Result<H.Target, ArsenalFailure> {
        resolve(host, ref ?? ".", call).flatMap { (target) -> Result<H.Target, ArsenalFailure> in
            host.callerID(call) == host.id(target) ? .success(target) : drivable(host, target, call, takesAway: takesAway)
        }
    }

    package static func other<H: ArsenalHost>(_ host: H, _ ref: String?, _ call: H.Call, in scope: H.Scope? = nil, takesAway: Bool = false) -> Result<H.Target, ArsenalFailure> {
        resolve(host, ref, call, in: scope).flatMap { (target) -> Result<H.Target, ArsenalFailure> in otherThan(host, target, call, takesAway: takesAway) }
    }

    package static func otherThan<H: ArsenalHost>(_ host: H, _ target: H.Target, _ call: H.Call, takesAway: Bool = false) -> Result<H.Target, ArsenalFailure> {
        guard host.callerID(call) != host.id(target) else { return .failure(.init(.refused, "Not this chat: it's the one asking.")) }
        return drivable(host, target, call, takesAway: takesAway).flatMap { (target) -> Result<H.Target, ArsenalFailure> in
            if let held = host.held(target) { return .failure(ArsenalFailure(.refused, held)) }
            return .success(target)
        }
    }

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
