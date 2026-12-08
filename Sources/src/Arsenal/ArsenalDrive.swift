import Foundation
import AgentTools
import KoreCore

/// What Drive adds (`z-docs/agent-protocol.md`): new chats in the caller's window, sends, stops,
/// a tab brought to the front, question cards answered, and Own's changes on the window's other
/// chats, each at or below the caller's own mode. Each goes through the control a person uses
/// (a new tab as ⌘T and a CLI's pick open it, a message as the composer sends it), so it looks
/// and runs the same; the receiving chat says who it came from. Approving stays the user's.
extension Chat {
    /// Held messages let in by another chat's agent (chat, by, messages), for the log: the app's
    /// on the Mac, kore-host's journal on a box.
    package static var heldLetIn: (_ chat: String, _ by: String, _ messages: Int) -> Void = { _, _, _ in }
    /// A card another chat's agent answered (chat, card, what was done, by whom), for the log: the
    /// app's on the Mac, kore-host's journal on a box.
    package static var cardAnswered: (_ chat: String, _ card: String, _ what: String, _ by: String) -> Void = { _, _, _, _ in }

    /// What it can do on its own now is no more than `other` can (`noFreer`), and it hasn't been
    /// told Always allow where `other` hasn't: Drive reaches it.
    package func noFreer(than other: Chat) -> Bool {
        let (mine, theirs) = (arsenalRank, other.arsenalRank)
        guard !alwaysAllowed || other.alwaysAllowed else { return false }
        return Self.noFreer(mine.id, unreviewed: mine.unreviewed, than: theirs.id, unreviewed: theirs.unreviewed)
    }

    /// Why Drive from `other` doesn't reach it (`noFreer` false), as the list can show it.
    package func freerLine(than other: Chat) -> String { Self.freerLine(always: alwaysAllowed && !other.alwaysAllowed) }

    /// `always`: told Always allow where the caller wasn't, which no mode shows.
    package static func freerLine(always: Bool) -> String {
        always ? "That chat was told Always allow and this one wasn't: only you drive it." : "That chat's mode is above this one's: only you drive it."
    }

    /// A message from another chat's agent: shown with where it came from, then sent as the
    /// composer would, queued while a turn runs. A "/" command only from the chat's own "/" list,
    /// and never one of `userCommands` (the owner, 2026-11-15); a "!" shell line never.
    /// `sender`: the chat it's from, which its row's tag shows; without one (a caller outside
    /// Kore, or a chat on the same box), a notice row before it says `caller`.
    package func arsenalSend(
        _ text: String, from caller: String, sender: MessageSender? = nil, reportTo: UUID? = nil, when: SendWhen = .now
    ) -> Result<String, ArsenalRefusal> {
        arsenalSend(text, from: caller, sender: sender, reportTo: reportTo, when: when, done: nil)
    }

    /// `arsenalSend`, and `done` once its CLI is up to take the message (or the chat took it
    /// another way), or with why it didn't go: the caller is answered only then, so a CLI that
    /// doesn't start is said, not lost.
    /// `reportTo`: the chat sending it, told once this chat's work on it ends (`arsenalReportDone`);
    /// kept in the record by `sender`'s key, for after a relaunch.
    /// `when`: `.queue` (Arsenal's default) holds it in Kore's queue until this chat's work has
    /// ended (`queueSend`), its report-to set as it goes; `.now` sends it to the CLI at once.
    package func arsenalSend(
        _ text: String, from caller: String, sender: MessageSender? = nil, reportTo: UUID? = nil, when: SendWhen = .now,
        done: (@MainActor (Result<Bool, Error>) -> Void)?
    ) -> Result<String, ArsenalRefusal> {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let refusal = Self.arsenalRefusal(text) { return .failure(refusal) }
        // A service's own lead is its one; anything after it, and anyone else's text, has none.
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
        // Not taken, it's its sender's to know, never left in this chat's composer for the user.
        var started: (@MainActor (Error?) -> Void)?
        var taken: (@MainActor (Result<Bool, Error>) -> Void)?
        if let done {
            // Whichever comes first: its CLI up (or not), or the chat taking it another way.
            let once = CallOnce(done)
            started = { (error: Error?) in
                if let error { once(.failure(error)) } else { once(.success(true)) }
            }
            taken = { (result: Result<Bool, Error>) in once(result) }
        }
        guard sendFromLink(text, giveBack: false, id: id, started: started, done: taken) else {
            return .failure(.init("This chat can't take a message right now."))
        }
        arsenalReportTo = reportTo
        // A new message's work: its cards are told of afresh.
        arsenalCardsReported = []
        keepReportTo(reportTo == nil ? nil : sender?.key)
        return .success(queued ? "Queued: it goes when the turn running there ends." : "Sent.")
    }

    /// What the sender is told of a message Kore holds.
    package static let heldLine = "Queued: Kore holds it until that chat's work ends (its turn, background work, cards), then sends it."

    /// Another sender's message dressed as a service's.
    package static let serviceLedRefusal = ArsenalRefusal("Only a service's messages start with \u{201C}From service\u{201D}: say it another way.")

    /// The messages Kore holds for a chat from one sender (a chat or a service) at most: a sender
    /// that keeps sending into a chat that's stuck is told, not queued without end.
    package static let heldPerSender = 20
    package static let heldFullLine = "Kore holds \(heldPerSender) of your messages for that chat already: not sent. They go once its work ends."

    /// The first character that counts: invisible format characters (U+200B, U+FEFF, U+2060, …)
    /// before a "/" or "!" don't hide it, as a CLI may drop them.
    nonisolated package static func arsenalLead(_ text: String) -> Unicode.Scalar? {
        text.unicodeScalars.first { !$0.properties.isWhitespace && $0.properties.generalCategory != .format }
    }

    /// Why no chat takes this message from an agent, whatever chat it is: empty, a "!" shell
    /// line, or a "/" command only the user runs. A "/" in the chat's own list is the chat's to say.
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

    /// The "/" commands only the user runs: signing in and accounts, permissions, settings, the
    /// CLI's own exit, and what Kore sets with a command of its own (mode, model, effort, fast).
    package static let userCommands: Set<String> = [
        "login", "logout", "account", "usage", "upgrade", "extra-usage", "privacy-settings", "remote-control", "feedback", "bug",
        "permissions", "allowed-tools", "approvals", "add-dir", "sandbox", "sandbox-add-read-dir",
        "config", "settings", "hooks", "statusline", "terminal-setup", "mcp", "plugin", "plugins", "agents", "output-style",
        "theme", "vim", "ide", "keybindings", "install-github-app", "install-slack-app", "personality", "experimental",
        "exit", "quit", "plan", "model", "effort", "fast",
    ]

    /// Kore's own command for one of `userCommands`, where it has one.
    private static let koreSets = ["plan": "kore mode", "model": "kore model", "effort": "kore effort", "fast": "kore fast"]

    /// A "/" command it may send this chat: one its "/" list has, not one of `userCommands`.
    package func arsenalCommand(_ text: String) -> Result<Void, ArsenalRefusal> {
        let name = String(text.dropFirst().prefix { !$0.isWhitespace }).lowercased()
        guard !name.isEmpty else { return .failure(.init("A “/” needs a command after it.")) }
        if let kore = Self.koreSets[name] { return .failure(.init("Kore sets that: \(kore), not /\(name).")) }
        guard !Self.userCommands.contains(name) else {
            return .failure(.init("Only you run /\(name): sign-in, account, permission and settings commands are yours."))
        }
        // compact is Kore's own, as the context wheel's.
        guard name == "compact" || controls.commands.contains(where: { $0.kind != .kore && $0.name.lowercased() == name }) else {
            return .failure(.init("/\(name) isn't in this chat's “/” list."))
        }
        return .success(())
    }

    /// Held cross-session messages let in by another chat's agent at Window or above (the owner,
    /// 2026-11-18: ask here, answer there): never by a chat whose own message is held there, and
    /// never a hold a flag can't lift. The chat's line says who let them in.
    package func arsenalLetIn(_ card: Approval, senders: [Approval.HeldSender], by caller: Chat?) -> Result<String, ArsenalRefusal> {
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

    /// One of `senders` is `caller`: by its address while its CLI runs, or by its name.
    package static func sentAny(_ senders: [Approval.HeldSender], caller: Chat) -> Bool {
        sentAny(senders, address: caller.peerAddress, name: caller.title)
    }

    /// The same, from an address (`uds:/tmp/cc-socks/<pid>.sock`, `/private/tmp` or `/tmp`) and a name.
    package static func sentAny(_ senders: [Approval.HeldSender], address: String?, name: String) -> Bool {
        let socket = address.map { "/cc-socks/" + ($0 as NSString).lastPathComponent }
        return senders.contains { sender in
            if let socket, sender.from.hasSuffix(socket) { return true }
            return sender.name?.lowercased() == name.lowercased()
        }
    }

    /// A card answered by another chat's agent, as a person answers it (the owner, 2026-12-08:
    /// "it can fully continue or fully allow another chat"): any choice the card offers, Allow
    /// once, Always allow, a plan's approval, a question's answers, Deny, from a caller at any Act
    /// tier in a chat it reaches (the channel decides reach and tier; Read and Off never get here).
    /// Its own commands, its helpers' deletes, a chat it started: all its to allow. The owner's
    /// still: a sign-in, a secret question, a command that removes the working folder or one
    /// above it, a home folder or a system path (or one the card doesn't say), on any card, and an
    /// Always rule wider than the one line (`agentAlwaysRule`). The chat's line says who answered,
    /// as their sender tag names them, and the log has it.
    package func arsenalAnswer(
        _ cardId: String, _ choices: [String], deny: Bool, allow: Bool = false, always: Bool = false, by caller: Chat? = nil, tier: ArsenalTier? = nil
    ) -> Result<String, ArsenalRefusal> {
        guard let card = approvals.pending.first(where: { $0.id == cardId }) else { return .failure(.init("That card was answered or withdrawn.")) }
        guard !card.signIn else { return .failure(.init("Only you answer a sign-in.")) }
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
            // Approved as it stands: the chat's mode stays (Accept edits is the owner's raise).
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
                    // Kore keeps Codex's (`AgentRules`): this card once, the chat's later ones for the line after the checks.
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

    /// A card's shell command: Claude's Bash, Codex's command (with network or not), or any card
    /// that carries one.
    static func isCommand(_ card: Approval) -> Bool {
        card.command != nil || card.tool == "Bash" || card.tool?.hasPrefix("commandExecution") == true
    }

    /// Why an agent can't allow a card's command, once or always (Edge Cases FC1-1, 2026-12-08):
    /// it removes the working folder or one above it, a home folder or a system path
    /// (`KoreAlwaysRule.critical`), it removes something Kore can't tell (`unseenRemoval`: a
    /// command's output, backticks, an unknown variable, a glob above the folder; N1), or the card
    /// doesn't say its command (an older box's) so Kore can't check it. On every card, an Auto ask or a plain one, here and on a box alike.
    static func commandRefusal(_ card: Approval, folder: String) -> ArsenalRefusal? {
        guard isCommand(card) else { return nil }
        guard let command = card.command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .init("Only you allow this: the card doesn't say its command, so Kore can't check it.")
        }
        let cwd = card.cwd ?? folder
        if KoreAlwaysRule.critical(command, cwd: cwd) {
            return .init("Only you allow this: it removes the working folder or one above it, a home folder or a system path.")
        }
        // `rsync --delete`, `mv`, `dd`, `truncate`, `shred`, `git clean` there, or onto a disk (0.3.14).
        if KoreAlwaysRule.harms(command, cwd: cwd) { return .init(Self.harmsLine) }
        // Kore can't tell what it removes, so it can't rule out the above (Edge Cases N1).
        guard KoreAlwaysRule.unseenRemoval(command, cwd: cwd) else { return nil }
        return .init("Only you allow this: Kore can't tell what it removes.")
    }

    /// The rule an agent's Always allow keeps on a command card, when it is the one line and no
    /// wider: the card's rule without a `*`, or Codex's for-this-session approval of the line
    /// (no proposed prefix). Nil for a wildcard (`git push *`, Codex's prefix) or a rule the card
    /// doesn't say (Claude's own suggestions): the owner's to keep (Edge Cases FC1-1).
    static func agentAlwaysRule(_ card: Approval) -> String? {
        if let rule = card.alwaysRule { return rule.contains("*") ? nil : rule }
        guard card.tool?.hasPrefix("commandExecution") == true, !card.autoStop else { return nil }
        return card.command
    }

    /// `commandRefusal`, and on Always a rule wider than the line (where the card offers one).
    static func agentRefusal(_ card: Approval, always: Bool, folder: String) -> ArsenalRefusal? {
        if let refusal = commandRefusal(card, folder: folder) { return refusal }
        guard always, card.canAlwaysAllow, isCommand(card), agentAlwaysRule(card) == nil else { return nil }
        return .init(wideAlwaysLine)
    }

    /// An agent's Always rule, recorded before it's kept (`AgentRules`): who, at what tier, when.
    /// Only from a chat on this chat's device: the record, its lapse with the agent's tier and its
    /// Revoke all live where both are; across devices, Allow once.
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

    static let harmsLine = "Only you allow this: it removes or overwrites the working folder or one above it, a home folder, a system path or a disk."

    static let acrossDevicesLine = "An Always rule from a chat on another device stays yours: allow it once."

    /// A Codex card an agent's Always rule for this chat allows (`AgentRules`): answered at once,
    /// with a line saying by which rule, after the checks every match gets. Matched but no longer
    /// allowed (taken back, the agent's tier dropped, a critical or unseen removal): the card
    /// stays, its line saying why. Nil: no rule of an agent's matches.
    package func agentRuleAnswer(_ ask: Approval) -> (allow: Bool, line: String)? {
        guard providerID == "codex", !answeredThere, ask.isPermission, !ask.autoStop, ask.plan == nil,
            ask.tool?.hasPrefix("commandExecution") == true, let command = ask.command,
            let rule = AgentRules.match(command, in: AgentRules.codex(chat: arsenalKey, home: services.agentRulesHome)), rule.rule == command
        else { return nil }
        if let why = AgentRules.recheck(command, rule: rule, cwd: ask.cwd ?? folder.path) { return (false, why) }
        return (true, "Allowed by the Always rule \(rule.by) kept · \(KoreAlwaysRule.shown(rule.rule))")
    }

    static let wideAlwaysLine = "Only you keep a rule wider than this one line: allow it once."

    /// The card's result in this chat's transcript ("Allowed by “Kore-main” (10ea5a9b) · mybox ·
    /// Run ls") and in the log; `said`, the caller's answer.
    func answered(_ card: Approval, _ what: String, _ by: String, _ subject: String, _ said: String) -> Result<String, ArsenalRefusal> {
        note("\(what) by \(by) · \(subject)")
        Self.cardAnswered(shortID, card.title, what, by)
        return .success(said)
    }

    /// Who answered, as their sender tag names them: its name, its short id, and its device when
    /// it isn't this chat's ("Mac", or the box's alias).
    static func answeredBy(_ caller: Chat?, in chat: Chat) -> String {
        guard let caller else { return "an agent" }
        let sender = caller.asSender
        let device = sender.device == boxAlias(chat) ? "" : " · " + (sender.device ?? "Mac")
        return "\u{201C}\(sender.name)\u{201D} (\(sender.short))" + device
    }
}

extension Chat {
    /// Claude keeps an Always rule in the folder's `.claude/settings.local.json`, which every
    /// Claude chat in that folder on that device reads: `other` has the rule this chat kept
    /// (Edge Cases FC1-2). Codex keeps its for this session alone.
    package func sharesAlwaysRules(with other: Chat) -> Bool {
        other !== self && providerID == "claude" && other.providerID == "claude" && services.onBox == other.services.onBox
            && Self.boxAlias(self) == Self.boxAlias(other) && folder.standardizedFileURL.path == other.folder.standardizedFileURL.path
    }

    /// `caller` made this chat, or made, forked or woke one that did, while this one has been open:
    /// its agent could have the new chat run what it wants and allow that itself.
    package func arsenalStarted(by caller: Chat) -> Bool { arsenalOrigins.contains(caller.arsenalKey) }

    /// The chat it was made from, and that chat's own origins: what a chat made by `caller` keeps.
    package static func origins(madeBy caller: Chat) -> [String] { [caller.arsenalKey] + caller.arsenalOrigins.filter { $0 != caller.arsenalKey } }

    /// The lowest tier that runs a command Auto asks about for another chat (the owner, 2026-11-21;
    /// Window since 2026-12-04, in its window: the channel's reach decides which chats).
    package static let autoAskFloor = ArsenalTier.own

    /// An Auto card (Claude's "Claude stopped", Codex's review) run once, or Always allowed, by
    /// another chat's agent (the owner, 2026-11-21): a caller at Window or above, in any mode, in
    /// any chat it reaches, its own included (the owner, 2026-12-08), never a forced removal of the working folder or above, a home folder or a system path
    /// (`KoreAlwaysRule.critical`). The same answer as the person's Run once or Always allow.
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

/// Each CLI's models as a chat of it last listed them in this run, so Drive can check a model for a
/// CLI with no chat open in the caller's window. Codex's are read once, when Drive is first given
/// and no Codex chat has listed them, from a short-lived app-server (`model/list`).
@MainActor
package enum ArsenalModels {
    package private(set) static var seen: [String: [ModelOption]] = [:]

    package static func record(_ provider: String, _ models: [ModelOption]) {
        if !models.isEmpty { seen[provider] = models }
    }

    /// A model by its id or name, as the CLI lists it, case, spaces, hyphens and underscores aside:
    /// "gpt 6 sol" is gpt-6-sol.
    package static func match(_ name: String, in models: [ModelOption]) -> ModelOption? {
        let wanted = key(name)
        guard !wanted.isEmpty else { return nil }
        return models.first { $0.id.lowercased() == name.lowercased() || $0.name.lowercased() == name.lowercased() }
            ?? models.first { key($0.id) == wanted || key($0.name) == wanted }
    }

    /// `match`, else the one model within one letter of it (a typo: "gpt 6.1 tera" is gpt-6.1-terra);
    /// several that close, or none, is a refusal naming them.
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
    /// One letter added, dropped or changed away from `other` (not equal, and neither empty). A
    /// change that touches a digit or a dot is never forgiven: gpt-5 isn't a typo of gpt-6.
    package func isNear(_ other: String) -> Bool {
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
        // What's left at the end is the one edit.
        if a[i...].contains(where: versioned) || b[j...].contains(where: versioned) { return false }
        return edits + (a.count - i) + (b.count - j) <= 1
    }
}
