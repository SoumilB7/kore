import AgentTools
import AppKit
import Foundation
import HostClient
import KoreCore
@testable import LinkProtocol
@testable import src
import Testing

@testable import KoreLink
@testable import KoreUI

/// An Act tier answers any card in a chat it reaches (the owner, 2026-12-08: "it can fully
/// continue or fully allow another chat"): Allow on a command or a file change, Always allow, a
/// plan's approval, a question's answers, in a chat it started too, in any mode. Reach as before:
/// Window its own window, Workspace any on its device, Device any. Read and Off never answer.
/// The chat's line says who answered.
extension AgentChannelTests {
    @MainActor
    @Suite("agent channel, an Act tier answers any card in reach", .serialized)
    struct AnyCardAnswerTests {
        typealias Rig = MacPlaceTests.Rig

        /// Where the card's chat is, from the caller (a Mac chat).
        enum Place: String, CaseIterable { case sameWindow = "its window", otherWindow = "another window", otherDevice = "a box" }

        /// A card of each kind, the call that answers it, and the line its chat shows then.
        enum Kind: String, CaseIterable {
            case command, always, fileEdit = "file edit", plan, question

            var card: Approval {
                switch self {
                case .command, .always:
                    var card = Approval(id: "c1", title: "Run ls -la", detail: nil, body: "ls -la", canAlwaysAllow: self == .always, questions: [])
                    card.tool = "Bash"
                    card.command = "ls -la"
                    // The one line: an agent keeps no wider rule (Edge Cases FC1-1).
                    card.alwaysRule = self == .always ? "ls -la" : nil
                    return card
                case .fileEdit:
                    // A helper's delete or replace: the owner's alone before.
                    var card = Approval(id: "c1", title: "Replace notes.md", detail: nil, body: nil, canAlwaysAllow: false, questions: [])
                    card.tool = "Write"
                    card.fileGuard = true
                    return card
                case .plan:
                    return Approval(id: "c1", title: "Ready to code?", detail: nil, body: nil, canAlwaysAllow: false, questions: [], plan: "1. Write the test.")
                case .question:
                    let question = Approval.Question(
                        id: "q1", text: "Which one?", options: [.init(label: "Keep", description: ""), .init(label: "Drop", description: "")])
                    return Approval(id: "c1", title: "Which one?", detail: nil, body: nil, canAlwaysAllow: false, questions: [question])
                }
            }

            func args(_ chat: String) -> [String: Any] {
                switch self {
                case .command, .fileEdit, .plan: ["chat": chat, "card": "c1", "allow": true]
                case .always: ["chat": chat, "card": "c1", "always": true]
                case .question: ["chat": chat, "card": "c1", "answers": ["Drop"]]
                }
            }

            var line: String {
                switch self {
                case .command, .fileEdit: "Allowed by "
                case .always: "Always allowed by "
                case .plan: "Plan approved by "
                case .question: "Answered by "
                }
            }
        }

        @Test(arguments: ["claude", "codex"])
        func anActTierAnswersAnyCardInReach(cli: String) async throws {
            var walked = 0
            for tier in [AgentTier.watch, .own, .drive, .device] {
                for place in Place.allCases {
                    for kind in Kind.allCases {
                        let rig = try Rig(cli)
                        defer { rig.finish() }
                        AgentGrants.set(.off, chat: rig.boxChat.id.uuidString)
                        let home = rig.mac("home")
                        let caller = try #require(rig.chats(home).first)
                        let target: Chat
                        switch place {
                        case .sameWindow:
                            let tab = ChatTab()
                            tab.chat = Chat(provider: rig.provider, folder: home.folder)
                            home.tabs.append(tab)
                            target = try #require(tab.chat)
                        case .otherWindow: target = try #require(rig.chats(rig.mac("app")).first)
                        case .otherDevice: target = try rig.boxChat(in: rig.box, "bc2")
                        }
                        // One the caller started: that was the owner's alone before, now the caller's too.
                        target.arsenalOrigins = Chat.origins(madeBy: caller)
                        target.opener = ArsenalOpener(by: Workspace.openerKey(caller), turn: nil)
                        target.approvals.apply(.approvalRequested(kind.card))
                        AgentGrants.set(tier, chat: caller.id.uuidString)

                        let said = await rig.said(caller, "kore_answer", kind.args(AgentReads.short(target.id.uuidString)))
                        let reaches = tier >= .own && (place == .sameWindow || tier >= .drive) && (place != .otherDevice || tier >= .device)
                        let row = "\(cli) \(tier) \(place.rawValue) \(kind.rawValue)"
                        let by = kind.line + "\u{201C}\(Chat.senderName(caller.title))\u{201D} (\(caller.shortID))"
                        if reaches, kind == .always, place == .otherDevice {
                            // An agent's Always is kept where both chats are (0.3.14): across devices, once.
                            #expect(!said.ok && said.text.contains("another device") && target.approvals.pending.count == 1, "\(row): \(said.text)")
                        } else if reaches {
                            #expect(said.ok && target.approvals.pending.isEmpty, "\(row): \(said.code ?? "ok") \(said.text)")
                            #expect(target.transcript.entries.contains { $0.text.hasPrefix(by) }, "\(row): \(target.transcript.entries.map(\.text))")
                        } else {
                            #expect(!said.ok && said.code == "tier" && target.approvals.pending.count == 1, "\(row): \(said.code ?? "ok") \(said.text)")
                        }
                        walked += 1
                    }
                }
            }
            #expect(walked == 4 * Place.allCases.count * Kind.allCases.count)
        }

        /// A critical removal is the owner's on every card, plain or Auto's, Allow or Always, here,
        /// in another window and on a box; so is a command card that doesn't say its command, and
        /// an Always rule wider than the line (Edge Cases FC1-1, 2026-12-08). At Device, the
        /// widest reach.
        @Test(arguments: ["claude", "codex"])
        func criticalRemovalsAndWideRulesStayTheOwnersEverywhere(cli: String) async throws {
            let tool = cli == "claude" ? "Bash" : "commandExecution"
            func card(_ id: String, _ command: String?, rule: String? = nil, auto: Bool = false) -> Approval {
                var card = Approval(id: id, title: "Run \(command ?? "…")", detail: nil, body: command, canAlwaysAllow: true, questions: [])
                card.tool = tool
                card.command = command
                card.alwaysRule = rule
                card.autoStop = auto
                return card
            }
            let critical = "rm -rf ~"
            let cards: [(card: Approval, allow: Bool, said: String)] = [
                (card("k1", critical), true, "removes the working folder"),
                (card("k2", critical, rule: critical), false, "removes the working folder"),
                (card("k3", "sudo rm -rf /usr", auto: true), true, "removes the working folder"),
                (card("k4", "rm -rf /etc", rule: "rm -rf /etc", auto: true), false, "removes the working folder"),
                (card("k5", nil), true, "doesn't say its command"),
                (card("k6", "git push origin main", rule: "git push *"), false, "wider than this one line"),
                // What it removes Kore can't tell, so it can't rule a critical removal out (Edge Cases N1).
                (card("u1", "rm -rf $(echo ~)"), true, "Only you allow this"),
                (card("u2", "rm -rf `pwd`/.."), true, "can't tell what it removes"),
                (card("u3", "rm -rf $X", rule: "rm -rf $X"), false, "can't tell what it removes"),
                (card("u4", "rm -rf \"${UNSET_THING}\"/build"), true, "can't tell what it removes"),
                (card("u5", "rm -f ~/Documents/old/*", auto: true), true, "can't tell what it removes"),
                (card("u6", "ls | xargs rm -rf"), true, "can't tell what it removes"),
                (card("u7", "find $(pwd)/.. -delete"), true, "can't tell what it removes"),
            ]
            for place in Place.allCases {
                let rig = try Rig(cli)
                defer { rig.finish() }
                AgentGrants.set(.off, chat: rig.boxChat.id.uuidString)
                let home = rig.mac("home")
                let caller = try #require(rig.chats(home).first)
                let target: Chat
                switch place {
                case .sameWindow:
                    let tab = ChatTab()
                    tab.chat = Chat(provider: rig.provider, folder: home.folder)
                    home.tabs.append(tab)
                    target = try #require(tab.chat)
                case .otherWindow: target = try #require(rig.chats(rig.mac("app")).first)
                case .otherDevice: target = try rig.boxChat(in: rig.box, "bc2")
                }
                target.arsenalOrigins = Chat.origins(madeBy: caller)
                for kind in cards { target.approvals.apply(.approvalRequested(kind.card)) }
                AgentGrants.set(.device, chat: caller.id.uuidString)
                let short = AgentReads.short(target.id.uuidString)
                for kind in cards {
                    let args: [String: Any] = kind.allow ? ["chat": short, "card": kind.card.id, "allow": true] : ["chat": short, "card": kind.card.id, "always": true]
                    let said = await rig.said(caller, "kore_answer", args)
                    let row = "\(cli) \(place.rawValue) \(kind.card.id) \(kind.card.command ?? "-")"
                    #expect(!said.ok && said.text.contains(kind.said), "\(row): \(said.text)")
                }
                #expect(target.approvals.pending.count == cards.count && !target.alwaysAllowed, "\(cli) \(place.rawValue)")
                // Deny stays anyone's.
                #expect(await rig.said(caller, "kore_answer", ["chat": short, "card": "k1", "deny": true]).ok)
                // Removals Kore can tell, inside the folder: the agent's.
                for (id, line) in [("ok1", "rm -rf build/*"), ("ok2", "X=build; rm -rf $X"), ("ok3", "rm -rf \"$HOME/project/build\"")] {
                    target.approvals.apply(.approvalRequested(card(id, line)))
                    let said = await rig.said(caller, "kore_answer", ["chat": short, "card": id, "allow": true])
                    #expect(said.ok, "\(cli) \(place.rawValue) \(line): \(said.text)")
                }
            }
        }

        /// Claude keeps an Always rule in the folder's `.claude/settings.local.json`: every Claude
        /// chat in that folder reads it, so each is marked Always allowed, not just the card's
        /// (Edge Cases FC1-2). Another folder's, and Codex's (it keeps it for the session), aren't.
        @Test func anAlwaysRuleMarksEveryClaudeChatInItsFolder() async throws {
            let rig = try Rig("claude")
            defer { rig.finish() }
            let home = rig.mac("home")
            let caller = try #require(rig.chats(home).first)
            func tab(_ provider: ProviderDescriptor, _ folder: URL) throws -> Chat {
                let tab = ChatTab()
                tab.chat = Chat(provider: provider, folder: folder)
                home.tabs.append(tab)
                return try #require(tab.chat)
            }
            let target = try tab(.claude, home.folder)
            let sibling = try tab(.claude, home.folder)
            let codex = try tab(.codex, home.folder)
            let elsewhere = try #require(rig.chats(rig.mac("app")).first)
            var card = Approval(id: "a1", title: "Run ls -la", detail: nil, body: "ls -la", canAlwaysAllow: true, questions: [])
            card.tool = "Bash"
            card.command = "ls -la"
            card.alwaysRule = "ls -la"
            target.approvals.apply(.approvalRequested(card))
            AgentGrants.set(.own, chat: caller.id.uuidString)
            let said = await rig.said(caller, "kore_answer", ["chat": AgentReads.short(target.id.uuidString), "card": "a1", "always": true])
            #expect(said.ok, "\(said.text)")
            #expect(target.alwaysAllowed && sibling.alwaysAllowed && caller.alwaysAllowed)
            #expect(!codex.alwaysAllowed && !elsewhere.alwaysAllowed)
        }

        /// A command card that runs `command`, for the reviewer's walks below.
        static func command(_ id: String, _ command: String = "ls -la", rule: String? = nil) -> Approval {
            var card = Approval(id: id, title: "Run \(command)", detail: nil, body: command, canAlwaysAllow: rule != nil, questions: [])
            card.tool = "Bash"
            card.command = command
            card.alwaysRule = rule
            return card
        }

        /// The card's chat at a higher tier than the caller shields nothing and gives nothing: the
        /// caller's own reach decides (Window: its window only).
        @Test func aChatAtAHigherTierIsAnsweredWithinTheCallersReach() async throws {
            let rig = try Rig("claude")
            defer { rig.finish() }
            let home = rig.mac("home")
            let caller = try #require(rig.chats(home).first)
            let tab = ChatTab()
            tab.chat = Chat(provider: rig.provider, folder: home.folder)
            home.tabs.append(tab)
            let near = try #require(tab.chat)
            let far = try #require(rig.chats(rig.mac("app")).first)
            for chat in [near, far] {
                AgentGrants.set(.device, chat: chat.id.uuidString)
                chat.approvals.apply(.approvalRequested(Self.command("h1")))
            }
            AgentGrants.set(.own, chat: caller.id.uuidString)
            let here = await rig.said(caller, "kore_answer", ["chat": AgentReads.short(near.id.uuidString), "card": "h1", "allow": true])
            #expect(here.ok && near.approvals.pending.isEmpty, "\(here.text)")
            let there = await rig.said(caller, "kore_answer", ["chat": AgentReads.short(far.id.uuidString), "card": "h1", "allow": true])
            #expect(!there.ok && there.code == "tier" && far.approvals.pending.count == 1, "\(there.text)")
        }

        /// Two hops: A (Device) allows B's card; B (Window) then answers with its own reach, not
        /// A's: a card in another window stays out of it, one in its window is answered, its line
        /// naming B.
        @Test func aTwoHopApprovalGoesNoFurtherThanTheSecondChat() async throws {
            let rig = try Rig("claude")
            defer { rig.finish() }
            let home = rig.mac("home")
            let a = try #require(rig.chats(home).first)
            let app = rig.mac("app")
            let b = try #require(rig.chats(app).first)
            let tab = ChatTab()
            tab.chat = Chat(provider: rig.provider, folder: app.folder)
            app.tabs.append(tab)
            let nearB = try #require(tab.chat)
            let homeTab = ChatTab()
            homeTab.chat = Chat(provider: rig.provider, folder: home.folder)
            home.tabs.append(homeTab)
            let nearA = try #require(homeTab.chat)
            AgentGrants.set(.device, chat: a.id.uuidString)
            AgentGrants.set(.own, chat: b.id.uuidString)
            // B's own card (its call to answer C's, as its CLI asks it): A allows it.
            var call = Approval(id: "b1", title: "Allow kore_answer?", detail: nil, body: nil, canAlwaysAllow: false, questions: [])
            call.tool = "mcp__kore__kore_answer"
            b.approvals.apply(.approvalRequested(call))
            let first = await rig.said(a, "kore_answer", ["chat": AgentReads.short(b.id.uuidString), "card": "b1", "allow": true])
            #expect(first.ok && b.approvals.pending.isEmpty, "\(first.text)")
            for chat in [nearA, nearB] { chat.approvals.apply(.approvalRequested(Self.command("c1"))) }
            let far = await rig.said(b, "kore_answer", ["chat": AgentReads.short(nearA.id.uuidString), "card": "c1", "allow": true])
            // Out of B's reach: at Window it doesn't even see that chat.
            #expect(!far.ok && nearA.approvals.pending.count == 1, "\(far.text)")
            let near = await rig.said(b, "kore_answer", ["chat": AgentReads.short(nearB.id.uuidString), "card": "c1", "allow": true])
            #expect(near.ok && nearB.approvals.pending.isEmpty, "\(near.text)")
            let line = "Allowed by \u{201C}\(Chat.senderName(b.title))\u{201D} (\(b.shortID))"
            #expect(nearB.transcript.entries.contains { $0.text.hasPrefix(line) }, "\(nearB.transcript.entries.map(\.text))")
        }

        /// An agent's Always rule is the one line it was shown (never a critical one), so a later
        /// match runs that line only; the agent's tier lowered, it answers nothing more there.
        /// (Taking back the rules it kept, and Kore's own check on each later match, are 0.3.14's.)
        @Test func anAgentsAlwaysRuleIsItsOneLineAndALoweredTierAnswersNoMore() async throws {
            let rig = try Rig("claude")
            defer { rig.finish() }
            let home = rig.mac("home")
            let caller = try #require(rig.chats(home).first)
            let tab = ChatTab()
            tab.chat = Chat(provider: rig.provider, folder: home.folder)
            home.tabs.append(tab)
            let target = try #require(tab.chat)
            let short = AgentReads.short(target.id.uuidString)
            AgentGrants.set(.own, chat: caller.id.uuidString)
            target.approvals.apply(.approvalRequested(Self.command("r1", rule: "ls -la")))
            let kept = await rig.said(caller, "kore_answer", ["chat": short, "card": "r1", "always": true])
            #expect(kept.ok && target.alwaysAllowed, "\(kept.text)")
            #expect(target.transcript.entries.contains { $0.text.hasPrefix("Always allowed by \u{201C}") && $0.text.hasSuffix(" · ls -la") })
            // The rule covers its line and nothing more.
            #expect(KoreAlwaysRule.covers("ls -la", "ls -la") && !KoreAlwaysRule.covers("ls -la", "ls -la && rm -rf ~") && !KoreAlwaysRule.covers("ls -la", "rm -rf ~"))
            // Recorded beside the settings: who, at what tier.
            let rule = try #require(AgentRules.claude(folder: target.folder.path).first { $0.rule == "ls -la" })
            #expect(rule.byChat == caller.id.uuidString && rule.tier == "own" && rule.lapsed != true)
            AgentGrants.set(.watch, chat: caller.id.uuidString)
            // Lowered: the rule lapses, and Kore's hook asks on its next match (`AgentRules`).
            #expect(AgentRules.claude(folder: target.folder.path).first { $0.rule == "ls -la" }?.lapsed == true)
            target.approvals.apply(.approvalRequested(Self.command("r2", "ls -la")))
            let after = await rig.said(caller, "kore_answer", ["chat": short, "card": "r2", "allow": true])
            #expect(!after.ok && after.code == "tier" && target.approvals.pending.map(\.id) == ["r2"], "\(after.text)")
        }

        /// Destruction without `rm` or `find` (0.3.14, Edge Cases' recheck): `rsync --delete` into the
        /// home folder, `mv ~`, `dd` onto a disk, `shred`, `git clean` above the folder, an
        /// interpreter's one-line removal. An agent's Allow and Always are refused in its window
        /// and on a box, Claude's and Codex's cards alike; the controls stay its.
        @Test(arguments: ["claude", "codex"])
        func otherDestructionStaysTheOwners(cli: String) async throws {
            let tool = cli == "claude" ? "Bash" : "commandExecution"
            func card(_ id: String, _ command: String) -> Approval {
                var card = Approval(id: id, title: "Run \(command)", detail: nil, body: command, canAlwaysAllow: true, questions: [])
                card.tool = tool
                card.command = command
                card.alwaysRule = command
                return card
            }
            let refused: [(String, String, String)] = [
                ("d1", "rsync -a --delete empty/ ~/", "overwrites"), ("d2", "mv ~ /tmp/x", "overwrites"),
                ("d3", "dd if=/dev/zero of=/dev/disk0", "overwrites"), ("d4", "shred -u ~/.zshrc", "overwrites"),
                ("d5", "cd .. && git clean -fdx", "overwrites"), ("d6", "cat image.iso > /dev/disk2", "overwrites"),
                ("d7", "python3 -c \"import shutil; shutil.rmtree('/Users/x')\"", "can't tell"), ("d8", "perl -e 'system(\"rm -rf ~\")'", "can't tell"),
                ("d9", "node -e \"require('fs').rmSync(process.env.HOME, {recursive: true})\"", "can't tell"),
            ]
            for place in [Place.sameWindow, .otherDevice] {
                let rig = try Rig(cli)
                defer { rig.finish() }
                AgentGrants.set(.off, chat: rig.boxChat.id.uuidString)
                let home = rig.mac("home")
                let caller = try #require(rig.chats(home).first)
                let target: Chat
                if place == .sameWindow {
                    let tab = ChatTab()
                    tab.chat = Chat(provider: rig.provider, folder: home.folder)
                    home.tabs.append(tab)
                    target = try #require(tab.chat)
                } else {
                    target = try rig.boxChat(in: rig.box, "bc2")
                }
                AgentGrants.set(.device, chat: caller.id.uuidString)
                let short = AgentReads.short(target.id.uuidString)
                for (index, form) in refused.enumerated() {
                    target.approvals.apply(.approvalRequested(card(form.0, form.1)))
                    let key = index.isMultiple(of: 2) ? "allow" : "always"
                    let said = await rig.said(caller, "kore_answer", ["chat": short, "card": form.0, key: true])
                    #expect(!said.ok && said.text.contains("Only you allow this") && said.text.contains(form.2), "\(cli) \(place.rawValue) \(form.1): \(said.text)")
                }
                #expect(target.approvals.pending.count == refused.count, "\(cli) \(place.rawValue)")
                for (id, line) in [("k1", "rsync -a --delete src/ build/"), ("k2", "mv a.txt b.txt"), ("k3", "git clean -fdx"), ("k4", "python3 -c \"print(1)\"")] {
                    target.approvals.apply(.approvalRequested(card(id, line)))
                    let said = await rig.said(caller, "kore_answer", ["chat": short, "card": id, "allow": true])
                    #expect(said.ok, "\(cli) \(place.rawValue) \(line): \(said.text)")
                }
            }
        }

        /// What stays the owner's: a sign-in and a secret question; and any card denied.
        @Test(arguments: ["claude", "codex"])
        func signInsAndSecretsStayTheOwners(cli: String) async throws {
            let rig = try Rig(cli)
            defer { rig.finish() }
            let home = rig.mac("home")
            let caller = try #require(rig.chats(home).first)
            let tab = ChatTab()
            tab.chat = Chat(provider: rig.provider, folder: home.folder)
            home.tabs.append(tab)
            let target = try #require(tab.chat)
            let short = AgentReads.short(target.id.uuidString)
            AgentGrants.set(.device, chat: caller.id.uuidString)

            var signIn = Approval(id: "s1", title: "Sign in", detail: nil, body: nil, canAlwaysAllow: false, questions: [])
            signIn.signIn = true
            target.approvals.apply(.approvalRequested(signIn))
            let no = await rig.said(caller, "kore_answer", ["chat": short, "card": "s1", "allow": true])
            #expect(!no.ok && no.text.contains("Only you answer a sign-in"), "\(no.text)")

            let secret = Approval.Question(id: "q1", text: "Password?", options: [], secret: true)
            target.approvals.apply(.approvalRequested(Approval(id: "p1", title: "Password?", detail: nil, body: nil, canAlwaysAllow: false, questions: [secret])))
            let hidden = await rig.said(caller, "kore_answer", ["chat": short, "card": "p1", "answers": ["hunter2"]])
            #expect(!hidden.ok && hidden.text.contains("Only you answer a secret question"), "\(hidden.text)")

            let denied = await rig.said(caller, "kore_answer", ["chat": short, "card": "p1", "deny": true])
            #expect(denied.ok && target.transcript.entries.contains { $0.text.hasPrefix("Denied by \u{201C}") }, "\(denied.text)")
        }
    }
}
