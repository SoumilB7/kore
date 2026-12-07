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
                    card.alwaysRule = self == .always ? "ls *" : nil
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
                        if reaches {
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
