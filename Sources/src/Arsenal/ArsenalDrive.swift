import Foundation
import AgentTools
import KoreCore

extension Chat {
    package static var heldLetIn: (_ chat: String, _ by: String, _ messages: Int) -> Void = { _, _, _ in }
    package static var cardAnswered: (_ chat: String, _ card: String, _ what: String, _ by: String) -> Void = { _, _, _, _ in }

    package func noFreer(than other: Chat) -> Bool {
        let (mine, theirs) = (arsenalRank, other.arsenalRank)
        guard !alwaysAllowed || other.alwaysAllowed else { return false }
        return Self.noFreer(mine.id, unreviewed: mine.unreviewed, than: theirs.id, unreviewed: theirs.unreviewed)
    }

    package func freerLine(than other: Chat) -> String { Self.freerLine(always: alwaysAllowed && !other.alwaysAllowed) }

    package static func freerLine(always: Bool) -> String {
        always ? "That chat was told Always allow and this one wasn't: only you drive it." : "That chat's mode is above this one's: only you drive it."
    }

    package func arsenalSend(
        _ text: String, from caller: String, sender: MessageSender? = nil, reportTo: UUID? = nil, when: SendWhen = .now
    ) -> Result<String, ArsenalRefusal> {
        arsenalSend(text, from: caller, sender: sender, reportTo: reportTo, when: when, done: nil)
    }

    package func arsenalSend(
        _ text: String, from caller: String, sender: MessageSender? = nil, reportTo: UUID? = nil, when: SendWhen = .now,
        done: (@MainActor (Result<Bool, Error>) -> Void)?
    ) -> Result<String, ArsenalRefusal> {
        if let held = heldLine { return .failure(.init(held)) }
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let refusal = Self.arsenalRefusal(text) { return .failure(refusal) }
        if MessageSender.serviceLed(sender?.isService == true ? MessageSender.shownText(text, sender: sender) : text) { return .failure(Self.serviceLedRefusal) }
        if Self.arsenalLead(text) == "/" {
            text = String(String.UnicodeScalarView(text.unicodeScalars.drop { $0 != "/" }))
            if case .failure(let refusal) = arsenalCommand(text) { return .failure(refusal) }
        }
        if when == .queue, !queueGoesNow {
            guard !closed, !accountRestartPending else { return .failure(.init("This chat can't take a message right now.")) }
            if sender == nil { note("Arsenal · queued by \(caller)") }
            if let sender, sender.kind == .chat, heldSends.count(where: { $0.sender?.key == sender.key }) >= Self.heldPerSender {
                return .failure(.init(Self.heldFullLine))
            }
            queueSend(text, sender: sender, reportTo: reportTo == nil ? nil : sender?.key)
            done?(.success(true))
            return .success(Self.heldLine)
        }
        let queued = status.isRunning
        let id = UUID().uuidString.lowercased()
        if let sender { bindSender(sender, to: id, text: text, startsTurn: !queued) } else { note("Arsenal · sent by \(caller)") }
        var started: (@MainActor (Error?) -> Void)?
        var taken: (@MainActor (Result<Bool, Error>) -> Void)?
        if let done {
            let once = CallOnce(done)
            started = { (error: Error?) in
                if let error { once(.failure(error)) }
            }
            taken = { (result: Result<Bool, Error>) in once(result) }
        }
        guard sendFromLink(text, giveBack: false, id: id, started: started, done: taken) else {
            return .failure(.init("This chat can't take a message right now."))
        }
        arsenalReportTo = reportTo
        arsenalCardsReported = []
        keepReportTo(reportTo == nil ? nil : sender?.key)
        return .success(queued ? "Queued: it goes when the turn running there ends." : "Sent.")
    }

    package static let heldLine = "Queued: Kore holds it until that chat's work ends (its turn, background work, cards), then sends it."

    package static let serviceLedRefusal = ArsenalRefusal("Only a service's messages start with \u{201C}From service\u{201D}: say it another way.")

    static let heldPerSender = 20
    static let heldFullLine = "Kore holds \(heldPerSender) of your messages for that chat already: not sent. They go once its work ends."

    // CLIs may drop invisible format characters (U+200B, U+FEFF, U+2060) before a leading "/" or "!".
    nonisolated package static func arsenalLead(_ text: String) -> Unicode.Scalar? {
        text.unicodeScalars.first { !$0.properties.isWhitespace && $0.properties.generalCategory != .format }
    }

    package static func arsenalRefusal(_ text: String) -> ArsenalRefusal? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .init("A message needs some text.") }
        switch arsenalLead(text) {
        case "!": return .init("Only you run a “!” shell line.")
        case "/":
            let command = String(String.UnicodeScalarView(text.unicodeScalars.drop { $0 != "/" }))
            let name = String(command.dropFirst().prefix { !$0.isWhitespace }).lowercased()
            guard !name.isEmpty else { return .init("A “/” needs a command after it.") }
            if let kore = koreSets[name] { return .init("Kore sets that: \(kore), not /\(name).") }
            if userCommands.contains(name) { return .init("Only you run /\(name): sign-in, account, permission and settings commands are yours.") }
            return nil
        default: return nil
        }
    }

    static let userCommands: Set<String> = [
        "login", "logout", "account", "usage", "upgrade", "extra-usage", "privacy-settings", "remote-control", "feedback", "bug",
        "permissions", "allowed-tools", "approvals", "add-dir", "sandbox", "sandbox-add-read-dir",
        "config", "settings", "hooks", "statusline", "terminal-setup", "mcp", "plugin", "plugins", "agents", "output-style",
        "theme", "vim", "ide", "keybindings", "install-github-app", "install-slack-app", "personality", "experimental",
        "exit", "quit", "plan", "model", "effort", "fast",
    ]

    private static let koreSets = ["plan": "kore mode", "model": "kore model", "effort": "kore effort", "fast": "kore fast"]

    func arsenalCommand(_ text: String) -> Result<Void, ArsenalRefusal> {
        let name = String(text.dropFirst().prefix { !$0.isWhitespace }).lowercased()
        guard !name.isEmpty else { return .failure(.init("A “/” needs a command after it.")) }
        if let kore = Self.koreSets[name] { return .failure(.init("Kore sets that: \(kore), not /\(name).")) }
        guard !Self.userCommands.contains(name) else {
            return .failure(.init("Only you run /\(name): sign-in, account, permission and settings commands are yours."))
        }
        guard name == "compact" || controls.commands.contains(where: { $0.kind != .kore && $0.name.lowercased() == name }) else {
            return .failure(.init("/\(name) isn't in this chat's “/” list."))
        }
        return .success(())
    }

    func arsenalLetIn(_ card: Approval, senders: [Approval.HeldSender], by caller: Chat?) -> Result<String, ArsenalRefusal> {
        guard let caller else { return .failure(.init("Only a chat in Kore lets held messages in.")) }
        if let note = card.allowNote { return .failure(.init(note)) }
        if Self.sentAny(senders, caller: caller) {
            return .failure(.init("This chat sent one of the held messages: only you or another chat lets them in."))
        }
        let short = caller.shortID
        answerHeld(card, allow: true, by: short)
        Self.heldLetIn(shortID, short, senders.count)
        return .success("Let in.")
    }

    static func sentAny(_ senders: [Approval.HeldSender], caller: Chat) -> Bool {
        sentAny(senders, address: caller.peerAddress, name: caller.title)
    }

    static func sentAny(_ senders: [Approval.HeldSender], address: String?, name: String) -> Bool {
        let socket = address.map { "/cc-socks/" + ($0 as NSString).lastPathComponent }
        return senders.contains { sender in
            if let socket, sender.from.hasSuffix(socket) { return true }
            return sender.name?.lowercased() == name.lowercased()
        }
    }

    package func arsenalAnswer(
        _ cardId: String, _ choices: [String], deny: Bool, allow: Bool = false, always: Bool = false, by caller: Chat? = nil, opened: Bool = false,
        tier: ArsenalTier? = nil
    ) -> Result<String, ArsenalRefusal> {
        guard let card = approvals.pending.first(where: { $0.id == cardId }) else { return .failure(.init("That card was answered or withdrawn.")) }
        guard !card.signIn else { return .failure(.init("Only you answer a sign-in.")) }
        guard !card.fileGuard || caller == nil || opened else { return .failure(.init(Self.helperCardLine)) }
        let by = Self.answeredBy(caller, in: self)
        if deny {
            answer(card, .deny)
            return answered(card, "Denied", by, card.title, "Denied.")
        }
        if allow, let senders = card.held {
            return arsenalLetIn(card, senders: senders, by: caller)
        }
        if allow || always, card.autoStop { return arsenalRunAutoAsk(card, always: always, by: caller, tier: tier) }
        if allow || always, card.plan == nil, let refusal = Self.agentRefusal(card, always: always, folder: folder.path) { return .failure(refusal) }
        if card.plan != nil, allow || always {
            answer(card, .approvePlan(autoAcceptEdits: false))
            return answered(card, "Plan approved", by, card.title, "Plan approved.")
        }
        if always {
            guard card.isPermission, card.canAlwaysAllow else {
                return .failure(.init(card.alwaysAllowNote ?? "This card has no Always allow: allow it once."))
            }
            if Self.isCommand(card), let rule = Self.agentAlwaysRule(card) {
                if let refusal = keepAgentRule(rule, by: caller, tier: tier) { return .failure(refusal) }
                if providerID == "codex" {
                    answer(card, .allow)
                    alwaysAllowed = true
                } else {
                    answer(card, .allowAlways)
                }
                services.agentRulesChanged(self)
            } else {
                answer(card, .allowAlways)
            }
            return answered(card, "Always allowed", by, Self.agentAlwaysRule(card).map(KoreAlwaysRule.shown) ?? card.title, "Always allowed.")
        }
        if allow {
            guard card.isPermission else { return .failure(.init("This card asks questions: give an answer for each.")) }
            if let note = card.allowNote { return .failure(.init(note)) }
            answer(card, .allow)
            return answered(card, "Allowed", by, card.title, "Allowed once.")
        }
        guard !card.questions.isEmpty else { return .failure(.init("Allow it, Always allow it or deny it: this card asks no questions.")) }
        guard choices.count == card.questions.count else { return .failure(.init("This card asks \(card.questions.count) question(s): give one answer each.")) }
        var answers: [String: [String]] = [:]
        for (question, choice) in zip(card.questions, choices) {
            guard !question.secret else { return .failure(.init("Only you answer a secret question.")) }
            if let option = question.options.first(where: { $0.label.lowercased() == choice.lowercased() }) {
                answers[question.id] = [option.label]
            } else if question.other, !choice.isEmpty, choice.count <= 2000 {
                answers[question.id] = [choice]
            } else {
                return .failure(.init("“\(question.text)” takes: " + question.options.map(\.label).joined(separator: ", ")))
            }
        }
        answer(card, .answers(answers))
        return answered(card, "Answered", by, card.title, "Answered.")
    }

    static func isCommand(_ card: Approval) -> Bool {
        card.command != nil || card.tool == "Bash" || card.tool?.hasPrefix("commandExecution") == true
    }

    static func commandRefusal(_ card: Approval, folder: String) -> ArsenalRefusal? {
        guard isCommand(card) else { return nil }
        guard let command = card.command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .init("Only you allow this: the card doesn't say its command, so Kore can't check it.")
        }
        let cwd = card.cwd ?? folder
        if KoreAlwaysRule.critical(command, cwd: cwd) {
            return .init("Only you allow this: it removes the working folder or one above it, a home folder or a system path.")
        }
        if KoreAlwaysRule.harms(command, cwd: cwd) { return .init(Self.harmsLine) }
        guard KoreAlwaysRule.unseenRemoval(command, cwd: cwd) else { return nil }
        return .init("Only you allow this: Kore can't tell what it removes.")
    }

    static func agentAlwaysRule(_ card: Approval) -> String? {
        if let rule = card.alwaysRule { return rule.contains("*") ? nil : rule }
        guard card.tool?.hasPrefix("commandExecution") == true, !card.autoStop else { return nil }
        return card.command
    }

    static func agentRefusal(_ card: Approval, always: Bool, folder: String) -> ArsenalRefusal? {
        if let refusal = commandRefusal(card, folder: folder) { return refusal }
        guard always, card.canAlwaysAllow, isCommand(card), agentAlwaysRule(card) == nil else { return nil }
        return .init(wideAlwaysLine)
    }

    func keepAgentRule(_ rule: String, by caller: Chat?, tier: ArsenalTier?) -> ArsenalRefusal? {
        guard let caller else { return .init("Only a chat in Kore keeps an Always rule: allow it once.") }
        guard caller.services.onBox == services.onBox, Self.boxAlias(caller) == Self.boxAlias(self) else {
            return .init(Self.acrossDevicesLine)
        }
        let codex = providerID == "codex"
        let kept = AgentRules.Rule(
            rule: rule, provider: providerID, chat: codex ? arsenalKey : nil, by: Self.answeredBy(caller, in: self), byChat: caller.arsenalKey,
            tier: (tier ?? .own).rawValue, at: Int64((Date().timeIntervalSince1970 * 1000).rounded()),
            existed: codex ? nil : AgentRules.settingHas(rule, folder: folder.path))
        do {
            try AgentRules.keep(kept, folder: folder.path, home: services.agentRulesHome)
        } catch {
            return .init("Kore couldn't record the rule (\(error.localizedDescription)): allow it once.")
        }
        return nil
    }

    static let helperCardLine = "Only you or the chat that opened this helper answers a card about deleting or overwriting files."

    static let harmsLine = "Only you allow this: it removes or overwrites the working folder or one above it, a home folder, a system path or a disk."

    static let acrossDevicesLine = "An Always rule from a chat on another device stays yours: allow it once."

    func agentRuleAnswer(_ ask: Approval) -> (allow: Bool, line: String)? {
        guard providerID == "codex", !answeredThere, ask.isPermission, !ask.autoStop, ask.plan == nil,
            ask.tool?.hasPrefix("commandExecution") == true, let command = ask.command,
            let rule = AgentRules.match(command, in: AgentRules.codex(chat: arsenalKey, home: services.agentRulesHome)), rule.rule == command
        else { return nil }
        if let why = AgentRules.recheck(command, rule: rule, cwd: ask.cwd ?? folder.path) { return (false, why) }
        return (true, "Allowed by the Always rule \(rule.by) kept · \(KoreAlwaysRule.shown(rule.rule))")
    }

    static let wideAlwaysLine = "Only you keep a rule wider than this one line: allow it once."

    func answered(_ card: Approval, _ what: String, _ by: String, _ subject: String, _ said: String) -> Result<String, ArsenalRefusal> {
        note("\(what) by \(by) · \(subject)")
        Self.cardAnswered(shortID, card.title, what, by)
        return .success(said)
    }

    static func answeredBy(_ caller: Chat?, in chat: Chat) -> String {
        guard let caller else { return "an agent" }
        let sender = caller.asSender
        let device = sender.device == boxAlias(chat) ? "" : " · " + (sender.device ?? "Mac")
        return "\u{201C}\(sender.name)\u{201D} (\(sender.short))" + device
    }
}

extension Chat {
    // Claude keeps Always rules in the folder's .claude/settings.local.json, shared by every Claude chat there.
    package func sharesAlwaysRules(with other: Chat) -> Bool {
        other !== self && providerID == "claude" && other.providerID == "claude" && services.onBox == other.services.onBox
            && Self.boxAlias(self) == Self.boxAlias(other) && folder.standardizedFileURL.path == other.folder.standardizedFileURL.path
    }

    package func arsenalStarted(by caller: Chat) -> Bool { arsenalOrigins.contains(caller.arsenalKey) }

    package static func origins(madeBy caller: Chat) -> [String] { [caller.arsenalKey] + caller.arsenalOrigins.filter { $0 != caller.arsenalKey } }

    static let autoAskFloor = ArsenalTier.own

    func arsenalRunAutoAsk(_ card: Approval, always: Bool, by caller: Chat?, tier: ArsenalTier?) -> Result<String, ArsenalRefusal> {
        if let note = card.allowNote { return .failure(.init(note)) }
        guard let caller else { return .failure(.init("Only a chat in Kore runs a command Auto asks about.")) }
        guard let tier, ArsenalTier.allCases.firstIndex(of: tier)! >= ArsenalTier.allCases.firstIndex(of: Self.autoAskFloor)! else {
            return .failure(.init("Running a command Auto asks about needs \(Self.autoAskFloor.title) or above: this chat has \(tier?.title ?? "Arsenal off")."))
        }
        if let refusal = Self.agentRefusal(card, always: always, folder: folder.path) { return .failure(refusal) }
        let by = Self.answeredBy(caller, in: self)
        if always {
            guard card.canAlwaysAllow, let rule = card.alwaysRule else {
                return .failure(.init(card.alwaysAllowNote ?? "This card has no Always allow: run it once."))
            }
            if let refusal = keepAgentRule(rule, by: caller, tier: tier) { return .failure(refusal) }
            answer(card, .allowAlways)
            services.agentRulesChanged(self)
            return answered(card, "Always allowed", by, KoreAlwaysRule.shown(rule), "Always allowed `\(KoreAlwaysRule.shown(rule))`.")
        }
        answer(card, .allow)
        return answered(card, "Allowed", by, card.command ?? card.title, "Ran once.")
    }
}

@MainActor
package enum ArsenalModels {
    package private(set) static var seen: [String: [ModelOption]] = [:]

    package static func record(_ provider: String, _ models: [ModelOption]) {
        if !models.isEmpty { seen[provider] = models }
    }

    package static func match(_ name: String, in models: [ModelOption]) -> ModelOption? {
        let wanted = key(name)
        guard !wanted.isEmpty else { return nil }
        return models.first { $0.id.lowercased() == name.lowercased() || $0.name.lowercased() == name.lowercased() }
            ?? models.first { key($0.id) == wanted || key($0.name) == wanted }
    }

    package static func find(_ name: String, in models: [ModelOption], cli: String) -> Result<ModelOption, ArsenalRefusal> {
        if let model = match(name, in: models) { return .success(model) }
        let wanted = key(name)
        let near = models.filter { key($0.id).isNear(wanted) || key($0.name).isNear(wanted) }
        if near.count == 1 { return .success(near[0]) }
        if near.count > 1 { return .failure(.init("“\(name.prefix(80))” is close to several: " + near.map(\.id).joined(separator: ", "))) }
        return .failure(.init("\(cli) offers: " + models.map(\.id).joined(separator: ", ")))
    }

    package static func key(_ text: String) -> String { text.lowercased().filter { !" -_".contains($0) } }
}

extension String {
    func isNear(_ other: String) -> Bool {
        let a = Array(self), b = Array(other)
        guard !a.isEmpty, !b.isEmpty, a != b, abs(a.count - b.count) <= 1 else { return false }
        let versioned = { (c: Character) in c.isNumber || c == "." }
        var i = 0, j = 0, edits = 0
        while i < a.count, j < b.count {
            if a[i] == b[j] {
                i += 1
                j += 1
                continue
            }
            edits += 1
            if edits > 1 { return false }
            if a.count > b.count {
                if versioned(a[i]) { return false }
                i += 1
            } else if b.count > a.count {
                if versioned(b[j]) { return false }
                j += 1
            } else {
                if versioned(a[i]) || versioned(b[j]) { return false }
                i += 1
                j += 1
            }
        }
        if a[i...].contains(where: versioned) || b[j...].contains(where: versioned) { return false }
        return edits + (a.count - i) + (b.count - j) <= 1
    }
}
