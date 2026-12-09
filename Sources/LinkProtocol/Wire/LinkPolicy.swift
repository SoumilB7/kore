import AgentTools
import Foundation
import src

/// What the local link may do in Kore, decided again for every command against the chat as it is
/// when the command is applied. The lists are frozen (`z-docs/link-protocol.md` §6): a change takes
/// a doc change and the owner's approval first. The link reaches Kore's chats, not the Mac: it can
/// follow, answer and send to them in any mode (owner, 2026-11-01), but never raise how much an
/// agent may do without asking.
package enum LinkPolicy {
    /// The most permissive mode a chat may be in for the link to send to it: every mode.
    package static let sendMaxLevel = ModeLevel.danger
    /// The most permissive mode the link may leave plan into: leaving plan into a mode where tools
    /// don't ask raises how much the agent may do.
    package static let leavePlanMaxLevel = ModeLevel.manual
    /// The longest message the link may send.
    package static let maxText = 64 * 1024
    /// Files a message from the link may carry.
    package static let maxBlobs = 10
    /// "/" commands the link always refuses: Kore's own entries (they open Kore's popups) and the
    /// CLI's sign-in, usage and remote commands they stand in for, which only work in a terminal.
    /// Any other command the chat offers may be sent, as on the Mac (owner, 2026-11-01).
    static let koreOnly: Set<String> = ["usage", "account", "login", "logout", "remote-control"]
    /// "/" commands the link refuses as reaching past the chat it's sent to: the claude CLI's
    /// /config (its settings, the default mode of every chat among them) and /heapdump (a dump of
    /// the CLI's memory on disk). Never listed to the link.
    package static let refused: Set<String> = ["config", "heapdump"]
    /// Typed controls Kore takes itself (`Chat.typedControl`): with full control only, as their
    /// `chat.setModel`, `chat.setEffort` and `chat.setFast`.
    static let controlCommands: Set<String> = ["model", "effort", "fast"]

    /// Whether a chat's command is listed to the link.
    package static func listed(_ name: String) -> Bool { !koreOnly.contains(name) && !refused.contains(name) }

    /// One chat as the policy sees it.
    package struct ChatFacts: Sendable, Equatable {
        package struct Card: Sendable, Equatable {
            package var kind: LinkCard.Kind
            package var digest: String
            /// The card offers Always allow of its own (`Approval.canAlwaysAllow`), and the shell
            /// command and folder it asks about, where it carries them: what a full grant's Always
            /// allow is checked against.
            package var canAlwaysAllow: Bool
            package var command: String?
            package var cwd: String?
            package init(kind: LinkCard.Kind, digest: String, canAlwaysAllow: Bool = false, command: String? = nil, cwd: String? = nil) {
                self.kind = kind
                self.digest = digest
                self.canAlwaysAllow = canAlwaysAllow
                self.command = command
                self.cwd = cwd
            }
        }

        /// The mode's level, and whether a plan switch kept apart from the modes is on (Codex).
        package var level: ModeLevel
        package var planOn: Bool
        /// The levels of the modes this chat offers, by id.
        package var modes: [String: ModeLevel]
        /// Cards waiting, by id.
        package var cards: [String: Card]
        /// The "/" commands the chat offers (CLI commands and skills, by name), and Kore's own
        /// entries in its "/" menu.
        package var commands: Set<String>
        package var koreEntries: Set<String>
        /// Why the chat can't have Arsenal now (Codex outside Full access); nil when it can.
        package var arsenalUnavailable: String?
        /// The chat has a plan switch apart from its modes (Codex): its "/plan" flips it.
        package var planToggle: Bool

        package init(
            level: ModeLevel, planOn: Bool = false, modes: [String: ModeLevel], cards: [String: Card] = [:], commands: Set<String> = [],
            koreEntries: Set<String> = [], arsenalUnavailable: String? = nil, planToggle: Bool = false
        ) {
            self.level = level
            self.planOn = planOn
            self.planToggle = planToggle
            self.modes = modes
            self.cards = cards
            self.commands = commands
            self.koreEntries = koreEntries
            self.arsenalUnavailable = arsenalUnavailable
        }

        /// What the agent may do now: a plan switch that's on means planning, whatever the mode.
        var effectiveLevel: ModeLevel { planOn ? .plan : level }
    }

    package enum Verdict: Sendable, Equatable {
        case allow
        case deny(ResultCode, String)
    }

    /// The longest title a rename may set.
    package static let maxTitle = SlashCommand.maxTitle
    /// The longest code a sign-in takes back from its manual page.
    static let maxSignInInput = 4096
    /// Arsenal's built tiers, lowest first: what `chat.setArsenal` takes besides "off". Full isn't
    /// built, so it is refused.
    package static let arsenalTiers = ["watch", "own", "drive", "device"]

    package static func check(_ command: LinkCommand, _ chat: ChatFacts?, control: LinkControlLevel = .standard, fullAccess: Bool = false) -> Verdict {
        switch command {
        case .unknown: return .deny(.invalid, "Kore doesn't know that command.")
        case .new: return .allow
        case .control(let kind, let args): return check(kind, args, chat, control: control)
        default: break
        }
        guard let chat else { return .deny(.goneChat, "That chat isn't open in Kore any more.") }
        switch command {
        case .send(let chatId, let text, let blobs):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty || !blobs.isEmpty, text.utf8.count <= maxText, blobs.count <= maxBlobs else {
                return .deny(.invalid, "Nothing to send, or too long.")
            }
            // The claude CLI runs a message starting with "!" as a shell command.
            if trimmed.hasPrefix("!") { return .deny(.command, "Shell commands can't be sent over the link.") }
            if trimmed.hasPrefix("/") {
                let name = String(trimmed.dropFirst().prefix { !$0.isWhitespace })
                if koreOnly.contains(name) || chat.koreEntries.contains(name) { return .deny(.command, "/\(name) is Kore's own; use it in Kore.") }
                if refused.contains(name) { return .deny(.command, "/\(name) reaches past this chat; use it where the chat runs, not over the link.") }
                // A plan switch's "/plan" flips it (`Chat.deliver`): what `chat.setPlan` may do.
                if name == "plan", chat.planToggle, blobs.isEmpty {
                    return check(.setPlan(chatId: chatId, on: !chat.planOn), chat, control: control, fullAccess: fullAccess)
                }
                if controlCommands.contains(name), blobs.isEmpty {
                    return control == .full ? .allow : .deny(.deniedControl, "/\(name) changes the chat's settings: that needs a grant with full control.")
                }
                // Kore's own rename, every chat's (`SlashCommand.rename`): within what ask may do.
                if name == SlashCommand.rename.name {
                    guard let title = SlashCommand.renameArgument(trimmed), !title.isEmpty else { return .deny(.invalid, SlashCommand.renameUsage) }
                    return title.count <= maxTitle ? .allow : .deny(.invalid, "A title is one line, up to 200 characters.")
                }
                guard name == "compact" || chat.commands.contains(name) else { return .deny(.command, "This chat doesn't offer /\(name).") }
            }
            return .allow
        case .stop:
            return .allow
        case .answer(_, let cardId, let action, let digest, _):
            guard let card = chat.cards[cardId] else { return .deny(.goneCard, "That was answered or withdrawn.") }
            if card.kind == .signIn { return .deny(.signIn, "Answer sign-ins in Kore.") }
            switch action {
            case .allowAlways: return .deny(.alwaysAllow, "Always allow can only be set in Kore.")
            case .approvePlanAcceptEdits where control != .full:
                return .deny(.raiseMode, "Approving with auto-accept edits raises the mode; do it in Kore.")
            default: break
            }
            let taken = actions(card.kind).union(control == .full && card.kind == .plan ? [.approvePlanAcceptEdits] : [])
            guard taken.contains(action) else { return .deny(.action, "That card doesn't take that answer.") }
            guard digest == card.digest else { return .deny(.staleCard, "The card changed; look again.") }
            // Implementing a plan, or approving one into the chat's own mode, leaves plan: the same
            // rule as `chat.planReady` and `chat.setPlan`. Approving into Accept edits (full
            // control only, above) goes to a mode under Auto.
            if (card.kind == .planReady && action == .implement) || (card.kind == .plan && action == .approvePlan), !mayLeavePlan(chat, control: control, fullAccess: fullAccess) {
                return .deny(.raiseMode, "Leaving plan raises the mode; do it in Kore.")
            }
            return .allow
        case .setMode(_, let modeId):
            guard let target = chat.modes[modeId] else { return .deny(.invalid, "This chat doesn't offer that mode.") }
            return target <= chat.level || (control == .full && target <= raiseTop(fullAccess))
                ? .allow : .deny(.raiseMode, control == .full ? "The link can raise a chat's mode up to Auto." : "The link can only lower a chat's mode.")
        case .setPlan(_, let on):
            // Plan is the lowest level: on lowers. Off goes back to the chat's own mode, which the
            // link may do only where tools still ask, or with full control.
            return on || !chat.planOn || mayLeavePlan(chat, control: control, fullAccess: fullAccess)
                ? .allow : .deny(.raiseMode, "Leaving plan raises the mode; do it in Kore.")
        case .planReady(_, let choice):
            guard chat.cards.values.contains(where: { $0.kind == .planReady }) else { return .deny(.goneCard, "No plan is waiting.") }
            return choice == .stay || mayLeavePlan(chat, control: control, fullAccess: fullAccess)
                ? .allow : .deny(.raiseMode, "Implementing leaves plan, which raises the mode; do it in Kore.")
        case .new, .unknown, .control:
            return .allow
        }
    }

    /// Leaving plan goes back to the chat's own mode: allowed where tools still ask, or up to Auto
    /// with full control (Full access too with `fullAccess`).
    static func mayLeavePlan(_ chat: ChatFacts, control: LinkControlLevel, fullAccess: Bool = false) -> Bool {
        chat.level <= leavePlanMaxLevel || (control == .full && chat.level <= raiseTop(fullAccess))
    }

    /// A 1.2 command: only with full control granted on the Mac this run. Full control widens
    /// what the link may arrange (chats, tabs, boards, windows, history). Always allow and `!`
    /// lines stay refused. Two exceptions, the owner's: Arsenal (1.3), which full control may turn
    /// on and raise to a built tier, as the Mac's tiers popup does; and a chat's mode (2026-11-10),
    /// which full control may raise up to Auto (`raiseCap`), never to Bypass or Full access.
    package static func check(_ kind: ControlKind, _ args: ControlArgs, _ chat: ChatFacts?, control: LinkControlLevel) -> Verdict {
        guard control == .full else { return .deny(.deniedControl, "Full control isn't granted in Kore for this run.") }
        if kind.onChat, chat == nil { return .deny(.goneChat, "That chat isn't open in Kore any more.") }
        switch kind {
        case .chatRename, .historyRename:
            let title = (args.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title.count <= maxTitle, !title.contains(where: \.isNewline) else { return .deny(.invalid, "A title is one line, up to 200 characters.") }
        case .chatSendAtReset:
            if let chat, case .deny(let code, let message) = check(.send(chatId: "", text: args.text ?? "", blobs: args.blobs ?? []), chat) {
                return .deny(code, message)
            }
        case .chatSetDraft:
            guard (args.text ?? "").utf8.count <= maxText else { return .deny(.invalid, "Too long.") }
            if let files = args.files, let refusal = DraftFile.refusal(files) { return .deny(.invalid, refusal) }
        case .chatSetAutoCompact:
            if let at = args.at, !(1...100).contains(at) { return .deny(.invalid, "A percentage from 1 to 100, or off.") }
        case .accountSignIn:
            guard args.provider != nil, [nil, "active", "new", "login"].contains(args.aim), args.aim != "login" || args.login != nil else {
                return .deny(.invalid, "A sign-in names its CLI, and a login when it's for one.")
            }
        case .accountSubmit:
            let input = (args.input ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard args.provider != nil, args.serial != nil, !input.isEmpty, input.utf8.count <= maxSignInInput, !input.contains(where: \.isNewline)
            else { return .deny(.invalid, "The code is one line.") }
        case .accountSwitch, .accountRemove:
            guard args.provider != nil, args.login != nil else { return .deny(.invalid, "Name the CLI and the login.") }
        case .accountCancel, .accountSignOut, .accountRefresh:
            guard args.provider != nil else { return .deny(.invalid, "Name the CLI.") }
        case .accountUsage:
            guard let provider = args.provider, LinkLogins.clis.contains(provider) else { return .deny(.invalid, "Name the CLI.") }
        case .accountPrivacy:
            guard args.on != nil else { return .deny(.invalid, "Say on or off.") }
        case .chatCopyVia:
            return copyVia(args.copy)
        case .chatSetArsenal:
            let tier = args.tier ?? ""
            if tier == "full" { return .deny(.invalid, "Arsenal's Full tier isn't built yet.") }
            guard tier == "off" || arsenalTiers.contains(tier) else { return .deny(.invalid, "Arsenal has no such tier.") }
            if tier != "off", let why = chat?.arsenalUnavailable { return .deny(.busy, why) }
        case .chatClose, .chatSelect, .chatSetModel, .chatSetEffort, .chatSetFast, .chatCompact, .chatFork, .chatRollback, .chatRetry, .chatContinue,
            .chatCancelContinue, .chatNew, .tabMove, .tabReopen, .groupSet, .groupEdit, .groupUngroup, .groupClose, .boardNew, .boardAttach,
            .boardDetach, .boardSection, .boardClose, .windowOpen, .windowReopen, .windowClose, .windowShown, .historyOpen, .historyArchive, .macStayAwake,
            .accountList, .chatSetPlanAllow, .arsenalStopAll, .arsenalSwitch, .foldersList, .folderAdd, .folderTrust, .authGh, .syncWatch,
            .syncUnwatch, .syncTree, .layoutImport, .layoutRollback, .chatReminder, .attnAck, .fsList, .fsRead, .fsMkdir, .fsWrite, .fsCreate, .fsRename, .fsDelete, .fsSearch,
            .fsWatch, .fsCopy, .fsCount,
            .fsCancel, .chatRelease, .chatAdopt, .chatMirror, .syncFlush, .chatCopy, .chatAdoptCopy, .syncApply, .fsStat, .fsFind, .fsUsage, .fsWork,
            .accountImport, .accountExport, .accountFingerprints, .pipeOpen, .pipeExpect, .pipeSend: break
        }
        return .allow
    }

    /// A box's cap: it checks the phone a copy is made for (`ControlArgs.phone`) against its own devices.
    package static let copyForCap = "copyFor"

    /// `chat.copyVia` (cap "copyVia"), as the Mac takes it: a source that is one chat or one past session, a
    /// target that is a window, plain ids (the ask's own too), a CLI Kore runs, a one-line title. Where each end is,
    /// and that the Mac knows it, the Mac checks as it runs it.
    package static func copyVia(_ ask: CopyAsk?) -> Verdict {
        guard let ask else { return .deny(.invalid, "Name the chat and where it goes.") }
        func plain(_ id: String?) -> Bool {
            guard let id else { return true }
            return (1...128).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.:".contains($0)) }
        }
        guard plain(ask.id) else { return .deny(.invalid, "Name the ask.") }
        for end in [ask.from, ask.to] {
            guard plain(end.windowId), plain(end.device), end.device.map({ UUID(uuidString: $0) != nil }) ?? true else {
                return .deny(.invalid, "Name the windows and devices.")
            }
        }
        guard (ask.from.chatId == nil) != (ask.from.sessionId == nil), plain(ask.from.chatId), plain(ask.from.sessionId) else {
            return .deny(.invalid, "Name one chat to copy.")
        }
        guard ask.to.chatId == nil, ask.to.sessionId == nil else { return .deny(.invalid, "A copy goes to a window.") }
        guard ["claude", "codex"].contains(ask.provider) else { return .deny(.invalid, "That isn't a CLI Kore runs.") }
        let title = ask.title.trimmingCharacters(in: .whitespaces)
        guard title.count <= maxTitle, !title.contains(where: \.isNewline) else { return .deny(.invalid, "A title is one line, up to 200 characters.") }
        return .allow
    }

    /// A forwarded backend call (1.5 `chat.call`): full control only, each case decided here, so a
    /// new one can't compile without its rule. Raises stop at Auto and `!` lines are refused, and
    /// no call carries a key. Always allow (owner, 2026-11-21) is a full grant's on a permission
    /// card that offers it, never on a critical removal (`KoreAlwaysRule.critical`); phones and act
    /// grants never set it.
    /// `fullAccess`: a Mac with full control of a box, which may raise into Full access (`raiseTop`).
    package static func check(_ command: ChatCommand, _ chat: ChatFacts?, control: LinkControlLevel, fullAccess: Bool = false) -> Verdict {
        guard control == .full else { return .deny(.deniedControl, "Driving a chat needs a grant with full control.") }
        if case .unknown(let tag) = command { return .deny(.invalid, "Unknown call: \(tag.isEmpty ? "?" : tag).") }
        guard let chat else { return .deny(.goneChat, "That chat isn't on the box any more.") }
        switch command {
        case .send(let text, let files, _, _):
            return check(.send(chatId: "", text: text, blobs: files.map(\.blob)), chat, control: control)
        case .respond(let approval, let decision):
            if chat.cards[approval]?.kind == .signIn { return .deny(.signIn, boxSignInLine) }
            switch decision {
            case .allowAlways: return mayAlwaysAllow(chat.cards[approval])
            // Into the chat's own mode: leaving plan's rule. Into Accept edits: under Auto.
            case .approvePlan(let acceptEdits):
                return acceptEdits || mayLeavePlan(chat, control: control, fullAccess: fullAccess) ? .allow : .deny(.raiseMode, boxCapLine)
            case .allow, .deny, .keepPlanning, .answers: return .allow
            }
        case .setMode(let mode):
            return check(.setMode(chatId: "", modeId: mode), chat, control: control, fullAccess: fullAccess)
        case .setPlanMode(let on):
            return check(.setPlan(chatId: "", on: on), chat, control: control, fullAccess: fullAccess)
        case .rename(let title):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && trimmed.count <= maxTitle && !trimmed.contains(where: \.isNewline)
                ? .allow : .deny(.invalid, "A title is one line, up to 200 characters.")
        case .compact(let instructions):
            return instructions.utf8.count <= maxText ? .allow : .deny(.invalid, "Too long.")
        case .keepRow(let text, _):
            // Only the row of a typed /compact, the one a chat shows without sending.
            return Chat.compactCommand(text) != nil && text.utf8.count <= maxText ? .allow : .deny(.invalid, "Only a /compact row is kept that way.")
        case .setRemoteControl:
            // The CLI's own remote hands the chat to another service: not from here.
            return .deny(.command, "Remote control isn't offered for box chats.")
        case .setAutoCompact(let at):
            return at.map { (1...100).contains($0) } ?? true ? .allow : .deny(.invalid, "A percentage from 1 to 100, or off.")
        case .setDraft(let text):
            return text.utf8.count <= maxText ? .allow : .deny(.invalid, "Too long.")
        case .setDraftFiles(let files):
            return DraftFile.refusal(files).map { .deny(.invalid, $0) } ?? .allow
        case .setArsenal(let tier, _, _):
            // The tier the client holds: it answers the agent's calls at it (1.6).
            return check(.chatSetArsenal, ControlArgs(tier: tier ?? "off"), chat, control: control)
        case .revokeAgentRule(let rule):
            // Takes power away: a full grant's, as any call.
            return rule.utf8.count <= maxText ? .allow : .deny(.invalid, "Too long.")
        case .setOpener(let opener, _):
            // Kept, or let go (the owner took the chat over): only a full grant calls at all.
            return opener.map(plainOpener) ?? true ? .allow : .deny(.invalid, "Name the chat that opened it.")
        case .interrupt, .setModel, .setEffort, .setFastMode, .stopAgent, .stopCommand, .backgroundCommand, .commandOutput, .watchCommands,
            .agentHistory, .fork, .forkAtEnd, .rollback, .restoreFiles, .earlier, .earlierMessages, .history, .unloadPoint, .unloaded, .usage, .useReset, .relaunch,
            .listModels, .close, .draft, .setPlanAllow:
            return .allow
        case .unknown:
            return .deny(.invalid, "Unknown call.")
        }
    }

    /// A full grant's Always allow on `card`: a permission that offers it, not a critical removal.
    static func mayAlwaysAllow(_ card: ChatFacts.Card?) -> Verdict {
        guard let card, card.kind == .permission, card.canAlwaysAllow else { return .deny(.alwaysAllow, boxNoAlwaysLine) }
        if let command = card.command, KoreAlwaysRule.critical(command, cwd: card.cwd) { return .deny(.alwaysAllow, boxCriticalAlwaysLine) }
        return .allow
    }

    /// The calls a full grant may make (1.5): every one but those this policy always refuses.
    package static let callable = ChatCommand.tags.filter { $0 != "setRemoteControl" }

    /// Why a box refuses `account.signOut`, whatever the grant.
    package static let boxSignOutRefused = "Kore doesn't sign anyone out on a box: that would end the login on every machine."
    /// A box's accounts are Claude's only: Codex keeps its one login (`account.refresh`).
    package static let boxAccountsClaudeOnly = "Accounts on a box are Claude's only for now."

    /// The sign-ins a box runs: the ones with no browser on the box. Never a key: no message
    /// carries one.
    package static let boxSignIns: Set<String> = ["claudeai", "chatgptDeviceCode"]

    /// A model or effort as a box takes it: a short plain id, so nothing odd reaches the CLI's
    /// arguments (the box also checks it against its CLI's list when it has one).
    /// An opener a link carries: its chat's plain id, and its turn's one line of at most 256 bytes.
    static func plainOpener(_ opener: ArsenalOpener) -> Bool {
        plainID(opener.by) && opener.turn.map { $0.utf8.count <= 256 && !$0.contains(where: \.isNewline) } ?? true
    }

    package static func plainID(_ id: String?) -> Bool {
        guard let id, (1...128).contains(id.count) else { return false }
        return id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._:[]-".unicodeScalars.contains($0) } && id.allSatisfy(\.isASCII)
    }

    /// A box's own control commands (1.4), each kind with its rule; anything else is refused.
    /// `levels`: the levels of the new chat's CLI's modes, for `chat.new`. A new chat starts at
    /// most where tools still ask, or at Auto with full control.
    package static func checkBox(
        _ kind: ControlKind, _ args: ControlArgs, _ chat: ChatFacts?, control: LinkControlLevel, levels: [String: ModeLevel] = [:], fullAccess: Bool = false
    ) -> Verdict {
        func full() -> Verdict { control == .full ? .allow : .deny(.deniedControl, "That needs a grant with full control.") }
        if kind.onChat, chat == nil { return .deny(.goneChat, "That chat isn't on the box any more.") }
        switch kind {
        case .chatNew:
            if let mode = args.mode, (levels[mode] ?? .danger) > (control == .full ? raiseTop(fullAccess) : leavePlanMaxLevel) {
                return .deny(.raiseMode, "A new chat can't start in that mode from here.")
            }
            if args.modelId != nil, !plainID(args.modelId) { return .deny(.invalid, "That isn't a model.") }
            if args.level != nil, !plainID(args.level) { return .deny(.invalid, "That isn't an effort.") }
            if let title = args.title, title.count > maxTitle || title.contains(where: \.isNewline) { return .deny(.invalid, "A title is one line, up to 200 characters.") }
            if let settings = args.settings {
                if !settings.plain { return .deny(.invalid, "Those aren't a chat's settings.") }
                if let mode = settings.mode, (levels[mode] ?? .danger) > (control == .full ? raiseTop(fullAccess) : leavePlanMaxLevel) {
                    return .deny(.raiseMode, "A new chat can't start in that mode from here.")
                }
                // What only a full grant sets on a chat: an Arsenal tier on, its login; commands
                // allowed in Plan, as a raise to Auto (`mayAllowInPlan`).
                if control != .full, settings.arsenal != nil || settings.login != nil {
                    return .deny(.deniedControl, "That needs a grant with full control.")
                }
                if settings.planAllow == true, !mayAllowInPlan(control: control, fullAccess: fullAccess) {
                    return .deny(.deniedControl, "That needs a grant with full control.")
                }
            }
            return .allow
        case .chatSetModel:
            return plainID(args.modelId) ? .allow : .deny(.invalid, "Name the chat and the model.")
        case .chatSetEffort:
            return plainID(args.level) ? .allow : .deny(.invalid, "Name the chat and the effort.")
        case .chatSetFast:
            return args.on != nil ? .allow : .deny(.invalid, "Name the chat and on or off.")
        case .chatClose, .foldersList, .folderAdd:
            return .allow
        case .folderTrust:
            // Trust is the Mac's to give: never a phone's or another act grant's.
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard LinkFiles.plainPath(args.path), args.on != nil else { return .deny(.invalid, "Name the folder and on or off.") }
            return .allow
        case .layoutImport:
            // The Mac's layout (S4: a dry run only); the box checks each folder and chat.
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard let layout = args.layout, layout.plain else {
                return .deny(.invalid, "A layout of at most \(LayoutExport.windowsMax) windows and \(LayoutExport.tabsMax) tabs each.")
            }
            return .allow
        case .syncWatch, .syncUnwatch, .syncTree:
            // The box also checks it serves the folder.
            guard let folder = args.folder, folder.hasPrefix("/"), !folder.contains("\0") else { return .deny(.invalid, "Name the folder.") }
            return .allow
        case .fsList, .fsRead, .fsMkdir:
            // 1.7: the box's files, full grants only. The box also checks where the path leads
            // (`HostFiles`): its home or a served folder, never through a link out of one.
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            if kind == .fsList, args.path == nil { return .allow }
            guard LinkFiles.plainPath(args.path) else { return .deny(.invalid, "An absolute path.") }
            if kind == .fsRead, let max = args.max, max < 0 { return .deny(.invalid, "A size of 0 or more.") }
            if kind == .fsRead, let offset = args.offset, offset < 0 { return .deny(.invalid, "An offset of 0 or more.") }
            return .allow
        case .fsWrite, .fsCreate, .fsDelete, .fsCount:
            // 1.8: inside served folders only (the box checks where the path leads).
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard LinkFiles.plainPath(args.path) else { return .deny(.invalid, "An absolute path.") }
            if kind == .fsWrite, [args.text != nil, args.data != nil, args.blob != nil].filter({ $0 }).count != 1 {
                return .deny(.invalid, "One of text, data or blob.")
            }
            // 1.12: a carry's landing only (the box checks the name again).
            if kind == .fsDelete, args.landing == true, !LinkFsOps.isLanding((LinkFiles.normalised(args.path ?? "") as NSString).lastPathComponent) {
                return .deny(.invalid, "Only a carry's landing.")
            }
            return .allow
        case .fsStat, .fsFind, .fsUsage, .fsWork:
            // 1.12: a folder's files and room (its home or a served folder), the paths under a
            // served folder. The box checks where the path leads.
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard LinkFiles.plainPath(args.path) else { return .deny(.invalid, "An absolute path.") }
            return .allow
        case .syncApply:
            // 1.12: a sync round's deletes and folders, each relative to a served folder, a few
            // thousand at most a call. The box opens each folder above a path without following a
            // link, and deletes files only.
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard LinkFiles.plainPath(args.root) else { return .deny(.invalid, "An absolute root.") }
            let paths = (args.deletes ?? []) + (args.mkdirs ?? [])
            guard paths.count <= LinkFsOps.applyMax else { return .deny(.invalid, "At most \(LinkFsOps.applyMax) paths at once.") }
            guard paths.allSatisfy(LinkFsOps.plainRelative) else { return .deny(.invalid, "Relative paths inside the folder.") }
            return .allow
        case .fsRename, .fsCopy:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard LinkFiles.plainPath(args.from), LinkFiles.plainPath(args.to) else { return .deny(.invalid, "Two absolute paths.") }
            return .allow
        case .fsCancel:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            return plainID(args.copyId) ? .allow : .deny(.invalid, "Name the copy.")
        case .fsSearch:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard LinkFiles.plainPath(args.root) else { return .deny(.invalid, "An absolute root.") }
            guard let query = args.query, !query.isEmpty, query.count <= 200, !query.contains("\0"), !query.contains(where: \.isNewline) else {
                return .deny(.invalid, "A query of one line, up to 200 characters.")
            }
            guard args.mode == nil || args.mode == "name" || args.mode == "text" else { return .deny(.invalid, "name or text.") }
            return .allow
        case .fsWatch:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            let folders = args.folders ?? []
            guard folders.count <= LinkFiles.watchMax, folders.allSatisfy(LinkFiles.plainPath) else { return .deny(.invalid, "Up to 64 absolute folders.") }
            return .allow
        case .tabReopen:
            // A closed chat back: named by `sourceId` (it isn't one of the box's chats until then).
            return args.sourceId != nil ? .allow : .deny(.invalid, "Name the chat.")
        case .windowClose:
            // 1.13: a folder's window on the box closes, its chats as tabs closing (kept, reopenable).
            // The box asks (`confirm.close`) when one is working, unless `force`, as a Mac does.
            return args.windowId != nil ? .allow : .deny(.invalid, "Name the window.")
        case .windowOpen:
            // 1.13: a closed folder's window back, by its `windowId` (a Mac's recents aren't a box's).
            return args.windowId != nil ? .allow : .deny(.invalid, "Name the window.")
        case .chatSelect:
            // D1: brought forward on the Mac showing its window (the box pushes it there).
            return .allow
        case .windowShown:
            // D1: the tab a Mac shows in a box window; a Mac's grant only.
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            return args.windowId != nil ? .allow : .deny(.invalid, "Name the window.")
        // 1.9: a chat's own operations, as a Mac window offers them. An act grant does the
        // ordinary ones; a full grant also what raises (an Arsenal tier on) or acts at a plan's
        // limit (Continue, a message at the reset). Always allow, `!` lines and keys stay refused.
        case .chatRename, .historyRename:
            if kind == .historyRename, args.sessionId == nil { return .deny(.invalid, "Name the chat.") }
            return check(kind, args, chat, control: .full)
        case .chatFork:
            guard args.entryId != nil || args.after == true else { return .deny(.invalid, "Name the message to fork from.") }
            return .allow
        case .chatCompact:
            return (args.instructions ?? "").utf8.count <= maxText ? .allow : .deny(.invalid, "Too long.")
        case .chatSetAutoCompact, .chatSetDraft:
            return check(kind, args, chat, control: .full)
        case .chatRetry, .chatCancelContinue, .arsenalStopAll:
            return .allow
        case .arsenalSwitch:
            // The box's switch back on: the owner's Mac, on the version it saw (F9).
            return full()
        case .chatRollback:
            // Destructive: the client confirms first; the box refuses while a turn runs.
            return args.entryId != nil ? .allow : .deny(.invalid, "Name the message to go back to.")
        case .chatContinue:
            return full()
        case .chatSendAtReset:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard (args.blobs ?? []).isEmpty else { return .deny(.invalid, "A message at the reset carries no files from here.") }
            return check(kind, args, chat, control: .full)
        case .historyOpen, .historyArchive:
            return args.sessionId != nil ? .allow : .deny(.invalid, "Name the chat.")
        case .chatSetArsenal:
            // Off lowers; a tier on raises what the chat's agent may do: full grants only.
            if (args.tier ?? "off") != "off", case .deny(let code, let message) = full() { return .deny(code, message) }
            return check(kind, args, chat, control: .full)
        case .chatSetPlanAllow:
            // Off lowers; on ranks like Auto (commands allowed on Auto's rails, `PlanAllowRails`):
            // as raising a mode to Auto.
            guard let on = args.on else { return .deny(.invalid, "Name the chat and on or off.") }
            if on, !mayAllowInPlan(control: control, fullAccess: fullAccess) { return .deny(.deniedControl, "That needs a grant with full control.") }
            return .allow
        case .authGh:
            return full()
        case .accountSignIn:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            if let method = args.method, !boxSignIns.contains(method) { return .deny(.invalid, "That sign-in isn't taken here.") }
            return check(kind, args, chat, control: control)
        case .accountSubmit, .accountCancel, .accountRefresh:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            return check(kind, args, chat, control: control)
        case .accountSignOut:
            // The owner's rule: Kore never signs anyone out of a box. A CLI's sign-out ends the
            // login (its tokens revoked) on every machine that holds it.
            return .deny(.invalid, boxSignOutRefused)
        case .accountList:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            return args.provider == "claude" ? .allow : .deny(.invalid, boxAccountsClaudeOnly)
        case .accountUsage:
            guard let provider = args.provider, LinkLogins.clis.contains(provider) else { return .deny(.invalid, "Name the CLI.") }
            // 1.14: without a login, a read of what the box pushes (`clis[].usage`): any grant
            // that acts (a phone). With one, that login's reading: full grants (the Mac).
            guard let login = args.login else { return .allow }
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard plainID(login), provider == "claude" || login == LinkAccount.main else { return .deny(.invalid, "Name the account.") }
            return .allow
        case .accountSwitch:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard args.provider == "claude" else { return .deny(.invalid, boxAccountsClaudeOnly) }
            guard let login = args.login, plainID(login) else { return .deny(.invalid, "Name the account.") }
            if kind == .accountSwitch, args.chatId == nil, args.folder == nil { return .deny(.invalid, "Name the chat or the folder.") }
            if let folder = args.folder, !folder.hasPrefix("/") || folder.contains("\0") { return .deny(.invalid, "Name the folder.") }
            return .allow
        // 1.16: rsync over KoreNet, full grants only. The words are checked here as the box takes
        // them (`PipeArgv`, in KoreNet), and where each path leads by the box (`HostPipes`).
        case .pipeOpen, .pipeExpect, .pipeSend:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            return LinkPipe.check(kind, args)
        // 1.14: a login moved, full grants only (`LinkClient` also requires the owner Mac on KoreNet).
        case .accountImport, .accountExport, .accountFingerprints:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            return LinkLogins.check(kind, args)
        // 1.10: a chat's move between the box and a Mac, full grants only. The box also checks
        // the chat's owner and gen, and where the files lead (its own staging folder only).
        case .chatRelease:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard args.chatId != nil, let phase = args.phase.flatMap(MovePhase.init(rawValue:)) else { return .deny(.invalid, "Name the chat and the phase.") }
            guard (args.gen ?? -1) >= 0 else { return .deny(.invalid, "Say the gen the move starts from.") }
            if phase != .prepare || args.moveId != nil, !LinkMoves.plainMoveID(args.moveId) { return .deny(.invalid, "Name the move.") }
            return .allow
        case .chatAdopt:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard let phase = args.phase.flatMap(MovePhase.init(rawValue:)), LinkMoves.plainMoveID(args.moveId) else { return .deny(.invalid, "Name the move and the phase.") }
            guard phase == .abort || (LinkMoves.plainSession(args.sessionId) && args.provider != nil && (args.gen ?? -1) >= 0) else {
                return .deny(.invalid, "Name the session, its CLI and the gen.")
            }
            if phase == .commit {
                guard let folder = args.folder, folder.hasPrefix("/"), !folder.contains("\0") else { return .deny(.invalid, "Name the folder.") }
                if args.modelId != nil, !plainID(args.modelId) { return .deny(.invalid, "That isn't a model.") }
                if args.level != nil, !plainID(args.level) { return .deny(.invalid, "That isn't an effort.") }
                if let title = args.title, title.count > maxTitle || title.contains(where: \.isNewline) { return .deny(.invalid, "A title is one line, up to 200 characters.") }
                if let settings = args.settings, !settings.plain { return .deny(.invalid, "Those aren't a chat's settings.") }
            }
            if let host = args.host, host.count > 100 || host.contains(where: \.isNewline) { return .deny(.invalid, "A name is one line.") }
            return .allow
        case .chatMirror:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard args.chatId != nil, (args.gen ?? -1) >= 0, (args.seq ?? -1) >= 0 else { return .deny(.invalid, "Name the chat, its gen and the first seq.") }
            guard (args.events?.items ?? []).count <= LinkMoves.mirrorMax else { return .deny(.invalid, "Too many events at once.") }
            return .allow
        case .syncFlush:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard let folder = args.folder, folder.hasPrefix("/"), !folder.contains("\0") else { return .deny(.invalid, "Name the folder.") }
            return .allow
        // 1.11: a chat copied, full grants only. `chat.copy` reads a chat's or past session's files
        // (prepare) or, for a cut, sends the source to the box's trash (commit); `chat.adoptCopy`
        // places a copy under a new session id. The box checks the folder and its staging.
        case .chatCopy:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard let phase = args.phase.flatMap(MovePhase.init(rawValue:)), phase != .abort, LinkMoves.plainSession(args.sourceId) else {
                return .deny(.invalid, "Name the chat and the phase.")
            }
            if let folder = args.folder, !folder.hasPrefix("/") || folder.contains("\0") { return .deny(.invalid, "Name the folder.") }
            return .allow
        case .chatAdoptCopy:
            if case .deny(let code, let message) = full() { return .deny(code, message) }
            guard let phase = args.phase.flatMap(MovePhase.init(rawValue:)), LinkMoves.plainMoveID(args.moveId) else { return .deny(.invalid, "Name the move and the phase.") }
            guard phase != .commit else {
                guard LinkMoves.plainSession(args.sessionId), LinkMoves.plainSession(args.sourceId), args.provider != nil else {
                    return .deny(.invalid, "Name both sessions and the CLI.")
                }
                guard let folder = args.folder, folder.hasPrefix("/"), !folder.contains("\0") else { return .deny(.invalid, "Name the folder.") }
                if args.modelId != nil, !plainID(args.modelId) { return .deny(.invalid, "That isn't a model.") }
                if args.level != nil, !plainID(args.level) { return .deny(.invalid, "That isn't an effort.") }
                for line in [args.title, args.copiedFrom].compactMap({ $0 }) where line.count > maxTitle * 2 || line.contains(where: \.isNewline) {
                    return .deny(.invalid, "A title is one line.")
                }
                if let settings = args.settings, !settings.plain { return .deny(.invalid, "Those aren't a chat's settings.") }
                return .allow
            }
            return .allow
        case .layoutRollback:
            // S6: back to each Mac's layout, the owner's Mac only (the box checks it's a Mac).
            return full()
        case .attnAck:
            // S6c (F30): what a viewer saw of a chat's turn ends; any viewer of it.
            return plainID(args.chatId) && (args.seen ?? -1) >= 0 ? .allow : .deny(.invalid, "Name the chat and what was seen.")
        case .chatReminder:
            // S6: a box chat's reminder, as a Mac's tab menu sets it; the box takes it once it lays
            // out its windows.
            return args.reminder.map(\.plain) ?? true ? .allow : .deny(.invalid, "A reminder: a time, and one line at most.")
        // S6: a box window's tabs, groups and boards, as a Mac window's (D4 C): the box takes them
        // once it lays out its windows, and says so before.
        case .tabMove:
            return plainID(args.tabId) && (args.index ?? 0) >= 0 ? .allow : .deny(.invalid, "Name the tab and where it goes.")
        case .groupSet:
            guard plainID(args.tabId) else { return .deny(.invalid, "Name the tab.") }
            return args.groupId == nil || plainID(args.groupId) ? .allow : .deny(.invalid, "Name the group, or new.")
        case .groupEdit:
            guard plainID(args.groupId) else { return .deny(.invalid, "Name the group.") }
            if let name = args.name, name.count > maxTitle || name.contains(where: \.isNewline) { return .deny(.invalid, "A group's name is one line.") }
            return args.color == nil || plainID(args.color) ? .allow : .deny(.invalid, "No such colour.")
        case .groupUngroup, .groupClose:
            return plainID(args.groupId) ? .allow : .deny(.invalid, "Name the group.")
        case .boardNew:
            return plainID(args.windowId) ? .allow : .deny(.invalid, "Name the window.")
        case .boardAttach, .boardDetach:
            guard plainID(args.boardTabId), plainID(args.chatId) else { return .deny(.invalid, "Name the board and the chat.") }
            return args.sectionId == nil || plainID(args.sectionId) ? .allow : .deny(.invalid, "Name the section, or new.")
        case .boardSection:
            guard plainID(args.boardTabId), plainID(args.sectionId) else { return .deny(.invalid, "Name the board and the section.") }
            if let name = args.name, name.count > maxTitle || name.contains(where: \.isNewline) { return .deny(.invalid, "A section's name is one line.") }
            return (args.name != nil) != (args.remove == true) ? .allow : .deny(.invalid, "One change at a time: a name, or remove.")
        case .boardClose:
            return plainID(args.boardTabId) ? .allow : .deny(.invalid, "Name the board.")
        case .windowReopen:
            return .allow
        case .macStayAwake, .accountRemove, .accountPrivacy, .chatCopyVia:
            return .deny(.invalid, notTaken)
        }
    }

    /// What a box says of a command it doesn't take (a Mac's window groups and boards): worded for
    /// the person who asked. Boxes before 0.3.5 said `notTakenBefore`.
    package static let notTaken = "A box doesn't do that."
    package static let notTakenBefore = "Not taken here."
    /// What a box says of a command newer than its kore-host. Boxes before 0.3.5 said
    /// `unknownBefore`.
    package static let unknownCommand = "The box's kore-host needs an update for that."
    package static let unknownBefore = "Unknown command."
    /// What a box says to a device whose grant only watches, of anything more.
    package static let watchOnly = "This device can only watch here."

    /// The answers each kind of card takes over the link. `approvePlan` starts the work in Manual.
    package static func actions(_ kind: LinkCard.Kind) -> Set<CardAction.ID> {
        switch kind {
        case .permission: [.allow, .deny]
        case .questions: [.submitAnswers, .deny]
        case .plan: [.approvePlan, .keepPlanning]
        case .planReady: [.implement, .stay]
        case .signIn, .unknown: []
        }
    }

    /// The highest a full-control client may raise a mode (owner, 2026-11-10: Auto, not Bypass or
    /// Full access).
    package static let raiseCap = ModeLevel.auto
    /// `mode` no higher than `raiseCap`: its own when it's at or below, else the highest of its
    /// CLI's modes that is (Full access → Auto, Codex's → Approve for me). What a box runs a chat
    /// in, and the most a chat the link carries on from another starts in.
    package static func cappedMode(_ mode: String, provider id: String, fullAccess: Bool = false) -> String {
        guard let provider = Registry.provider(id) else { return mode }
        let level = { (option: ModeOption) in ModeLevel(rawValue: option.level) ?? .danger }
        let top = raiseTop(fullAccess)
        guard let own = provider.modes.first(where: { $0.id == mode }), level(own) <= top else {
            return provider.modes.filter { $0.listed && level($0) <= raiseCap }.max { $0.level < $1.level }?.id ?? provider.modes[0].id
        }
        return mode
    }

    /// The mode a copy a phone asked for starts in (`chat.copyVia`): as a phone's new chat does, no
    /// higher than where tools still ask (`leavePlanMaxLevel`; more takes a signed raise). Its own
    /// when it's at or below, else its CLI's first mode, also when it says none.
    package static func askedMode(_ mode: String?, provider id: String) -> String? {
        guard let provider = Registry.provider(id) else { return nil }
        if let own = provider.modes.first(where: { $0.id == mode }), (ModeLevel(rawValue: own.level) ?? .danger) <= leavePlanMaxLevel { return own.id }
        return provider.modes[0].id
    }

    /// Allow commands in Plan on: it ranks like Auto (`PlanAllowRails`), so a link turns it on
    /// where it may raise a chat's mode to Auto: with full control.
    static func mayAllowInPlan(control: LinkControlLevel, fullAccess: Bool) -> Bool {
        control == .full && ModeLevel.auto <= raiseTop(fullAccess)
    }

    /// The highest a full-control client may raise a mode: Auto, or Full access for a Mac with
    /// full control of a box (`fullAccess`, owner 2026-11-22) and for a phone's mode raise its
    /// fingerprint signed (D13, owner 2026-12-09: "the last mode of the terminal the CLI inside
    /// it"). A phone's unsigned change, act and standard grants and Arsenal stay at Auto.
    static func raiseTop(_ fullAccess: Bool) -> ModeLevel { fullAccess ? .danger : raiseCap }
    /// A new chat from a session's message (a fork), as a link may make it: its history may end
    /// higher than it starts, so its ceiling (`ModeCeilings`) is what the link may start one at.
    package static func forkHeld(_ args: ControlArgs, control: LinkControlLevel, fullAccess: Bool) -> ControlArgs {
        let top = control == .full ? raiseTop(fullAccess) : leavePlanMaxLevel
        guard args.sessionId != nil, top < .danger else { return args }
        var held = args
        var settings = args.settings ?? ChatSettings()
        settings.modeCeiling = min(settings.modeCeiling ?? .max, top.rawValue)
        held.settings = settings
        return held
    }

    /// A phone's raise to Arsenal's Device on a box: given only at a Mac, with Touch ID (D13 keeps it).
    package static let deviceAtMacLine = "Arsenal's Device is turned on at your Mac, with Touch ID."

    /// What a box says in its welcome when a Mac with full control may put its chats in Full access.
    package static let fullAccessCap = "fullAccess"

    /// Full access on a box whose kore-host runs as root (claude refuses every bypass flag there).
    package static func boxRootLine(_ box: String) -> String { "Full access can't run as root on \(box)" }

    /// What a chat moved or copied to a box from Full access is told (`cappedMode`).
    package static func boxCappedLine(_ provider: String, to mode: String) -> String {
        let label = Registry.provider(provider)?.modes.first { $0.id == mode }?.label ?? mode
        return "Full access stays on this Mac: the box chat runs in \(label)"
    }

    /// What a box chat's picker and refusals say of the cap.
    package static let boxCapLine = "Box chats go up to Auto"
    /// What a box says in its welcome when a full grant may Always allow its chats' cards.
    package static let alwaysAllowCap = "alwaysAllow"
    /// Always allow on a box chat whose kore-host doesn't take it (before `alwaysAllowCap`): its
    /// cards don't offer it here.
    package static let boxAlwaysAllowOld = "Always allow needs a newer kore-host on this box"
    /// Always allow on a box chat this Mac only watches or acts in: a full grant's.
    package static let boxAlwaysAllowFull = "Always allow needs full control of this box"
    /// Always allow on a card that has none of its own (or is gone).
    static let boxNoAlwaysLine = "That card doesn't offer Always allow"
    /// Always allow on a forced removal of the folder, a parent, a home or a system path.
    package static let boxCriticalAlwaysLine = "Always allow never covers a removal like this"
    /// A CLI's sign-in in a box chat: not answered from here.
    package static let boxSignInLine = "Sign-ins in box chats aren't answered from here yet"

    /// The modes the link may switch a chat to: its own level and below; with full control, also
    /// up to Auto.
    package static func allowedModes(_ chat: ChatFacts, control: LinkControlLevel = .standard, fullAccess: Bool = false) -> Set<String> {
        let top = control == .full ? max(chat.level, raiseTop(fullAccess)) : chat.level
        return Set(chat.modes.filter { $0.value <= top }.keys)
    }
}

/// At most `limit` in any `window`.
package struct RateLimiter: Sendable {
    package let limit: Int
    package let window: TimeInterval
    private var times: [Date] = []

    package init(limit: Int, per window: TimeInterval) {
        self.limit = limit
        self.window = window
    }

    /// When the next one frees up, if there's no room at `now`; nil when there's room.
    package func nextFree(at now: Date = Date()) -> Date? {
        let live = times.filter { now.timeIntervalSince($0) < window }
        guard live.count >= limit, let oldest = live.min() else { return nil }
        return oldest.addingTimeInterval(window)
    }

    /// Takes one if there's room at `now`.
    package mutating func take(at now: Date = Date()) -> Bool {
        times.removeAll { now.timeIntervalSince($0) >= window }
        guard times.count < limit else { return false }
        times.append(now)
        return true
    }
}

/// Messages a second: a token bucket with a burst. Past 4× the rate (the bucket far in debt), the
/// link ends.
package struct MessageBucket: Sendable {
    package let rate: Double
    package let burst: Double
    private var tokens: Double
    private var debt: Double = 0
    private var last: Date?

    package init(rate: Double = 20, burst: Double = 40) {
        self.rate = rate
        self.burst = burst
        tokens = burst
    }

    package enum Verdict: Sendable, Equatable { case ok, over, far }

    package mutating func take(at now: Date = Date()) -> Verdict {
        if let last {
            let refill = now.timeIntervalSince(last) * rate
            tokens = min(burst, tokens + refill)
            debt = max(0, debt - refill)
        }
        last = now
        if tokens >= 1 {
            tokens -= 1
            return .ok
        }
        debt += 1
        // A second's worth at 4× the rate, past the burst.
        return debt > rate * 3 + burst ? .far : .over
    }
}
