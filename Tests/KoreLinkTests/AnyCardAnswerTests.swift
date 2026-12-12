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

extension AgentChannelTests {
    @MainActor
    @Suite("agent channel, an Act tier answers any card in reach", .serialized)
    struct AnyCardAnswerTests {
        typealias Rig = MacPlaceTests.Rig

        enum Place: String, CaseIterable { case sameWindow = "its window", otherWindow = "another window", otherDevice = "a box" }

        enum Kind: String, CaseIterable {
            case command, always, fileEdit = "file edit", plan, question

            var card: Approval {
                switch self {
                case .command, .always:
                    var card = Approval(id: "c1", title: "Run ls -la", detail: nil, body: "ls -la", canAlwaysAllow: self == .always, questions: [])
                    card.tool = "Bash"
                    card.command = "ls -la"
                    card.alwaysRule = self == .always ? "ls -la" : nil
                    return card
                case .fileEdit:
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
                        target.arsenalOrigins = Chat.origins(madeBy: caller)
                        target.opener = ArsenalOpener(by: Workspace.openerKey(caller), turn: nil)
                        target.approvals.apply(.approvalRequested(kind.card))
                        AgentGrants.set(tier, chat: caller.id.uuidString)

                        let said = await rig.said(caller, "kore_answer", kind.args(AgentReads.short(target.id.uuidString)))
                        let reaches = tier >= .own && (place == .sameWindow || tier >= .drive) && (place != .otherDevice || tier >= .device)
                        let row = "\(cli) \(tier) \(place.rawValue) \(kind.rawValue)"
                        let by = kind.line + "\u{201C}\(Chat.senderName(caller.title))\u{201D} (\(caller.shortID))"
                        if reaches, kind == .always, place == .otherDevice {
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
                #expect(await rig.said(caller, "kore_answer", ["chat": short, "card": "k1", "deny": true]).ok)
                for (id, line) in [("ok1", "rm -rf build/*"), ("ok2", "X=build; rm -rf $X"), ("ok3", "rm -rf \"$HOME/project/build\"")] {
                    target.approvals.apply(.approvalRequested(card(id, line)))
                    let said = await rig.said(caller, "kore_answer", ["chat": short, "card": id, "allow": true])
                    #expect(said.ok, "\(cli) \(place.rawValue) \(line): \(said.text)")
                }
            }
        }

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

        static func command(_ id: String, _ command: String = "ls -la", rule: String? = nil) -> Approval {
            var card = Approval(id: id, title: "Run \(command)", detail: nil, body: command, canAlwaysAllow: rule != nil, questions: [])
            card.tool = "Bash"
            card.command = command
            card.alwaysRule = rule
            return card
        }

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
            var call = Approval(id: "b1", title: "Allow kore_answer?", detail: nil, body: nil, canAlwaysAllow: false, questions: [])
            call.tool = "mcp__kore__kore_answer"
            b.approvals.apply(.approvalRequested(call))
            let first = await rig.said(a, "kore_answer", ["chat": AgentReads.short(b.id.uuidString), "card": "b1", "allow": true])
            #expect(first.ok && b.approvals.pending.isEmpty, "\(first.text)")
            for chat in [nearA, nearB] { chat.approvals.apply(.approvalRequested(Self.command("c1"))) }
            let far = await rig.said(b, "kore_answer", ["chat": AgentReads.short(nearA.id.uuidString), "card": "c1", "allow": true])
            #expect(!far.ok && nearA.approvals.pending.count == 1, "\(far.text)")
            let near = await rig.said(b, "kore_answer", ["chat": AgentReads.short(nearB.id.uuidString), "card": "c1", "allow": true])
            #expect(near.ok && nearB.approvals.pending.isEmpty, "\(near.text)")
            let line = "Allowed by \u{201C}\(Chat.senderName(b.title))\u{201D} (\(b.shortID))"
            #expect(nearB.transcript.entries.contains { $0.text.hasPrefix(line) }, "\(nearB.transcript.entries.map(\.text))")
        }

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
            #expect(KoreAlwaysRule.covers("ls -la", "ls -la") && !KoreAlwaysRule.covers("ls -la", "ls -la && rm -rf ~") && !KoreAlwaysRule.covers("ls -la", "rm -rf ~"))
            let rule = try #require(AgentRules.claude(folder: target.folder.path).first { $0.rule == "ls -la" })
            #expect(rule.byChat == caller.id.uuidString && rule.tier == "own" && rule.lapsed != true)
            AgentGrants.set(.watch, chat: caller.id.uuidString)
            #expect(AgentRules.claude(folder: target.folder.path).first { $0.rule == "ls -la" }?.lapsed == true)
            target.approvals.apply(.approvalRequested(Self.command("r2", "ls -la")))
            let after = await rig.said(caller, "kore_answer", ["chat": short, "card": "r2", "allow": true])
            #expect(!after.ok && after.code == "tier" && target.approvals.pending.map(\.id) == ["r2"], "\(after.text)")
        }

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
