import AgentTools
import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// On the box, through its own Arsenal, as on the Mac (the owner, 2026-12-08): a box chat at any
/// Act tier answers any card of a box chat it reaches, its own helper's too, in any mode; Read
/// doesn't. The chat's line says who, and the journal has it. Claude's and Codex's cards.
extension HostArsenalTests {
    @Test(arguments: ["claude", "codex"])
    func aBoxChatAnswersAnyCardInReach(cli: String) async throws {
        // Five cards at once, each its own id: a command, its Always, a helper's file change, a plan, a question.
        let cards: [(name: String, card: Approval, line: String)] = {
            var command = Approval(id: "c-command", title: "Run make", detail: nil, body: "make", canAlwaysAllow: false, questions: [])
            command.tool = "Bash"
            command.command = "make"
            var always = Approval(id: "c-always", title: "Run make test", detail: nil, body: "make test", canAlwaysAllow: true, questions: [])
            always.tool = "Bash"
            always.command = "make test"
            always.alwaysRule = "make *"
            var edit = Approval(id: "c-edit", title: "Replace notes.md", detail: nil, body: nil, canAlwaysAllow: false, questions: [])
            edit.tool = "Write"
            edit.fileGuard = true
            let plan = Approval(id: "c-plan", title: "Ready to code?", detail: nil, body: nil, canAlwaysAllow: false, questions: [], plan: "1. Build.")
            let question = Approval(
                id: "c-question", title: "Which?", detail: nil, body: nil, canAlwaysAllow: false,
                questions: [.init(id: "q1", text: "Which?", options: [.init(label: "Keep", description: ""), .init(label: "Drop", description: "")])])
            // Always last: told Always allow, the chat is freer than the caller and out of its reach.
            return [
                ("command", command, "Allowed by "), ("file edit", edit, "Allowed by "), ("plan", plan, "Plan approved by "),
                ("question", question, "Answered by "), ("always", always, "Always allowed by "),
            ]
        }()
        let until = Int64((Date().timeIntervalSince1970 + 3600) * 1000)
        for tier in ["watch", "own", "drive", "device"] {
            let made = Made()
            let rig = try HostRig()
            defer { rig.finish() }
            rig.host.sessionEnv["HOME"] = rig.root.path
            try rig.host.start()
            rig.host.services.backend = { _, _ in
                let backend = BusyStandIn()
                made.all.append(backend)
                return backend
            }
            let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: nil))
            let target = try #require(rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: nil))
            let me = try caller(rig, hc)
            let mine = try #require(rig.host.live(hc))
            let theirs = try #require(rig.host.live(target))
            // Its own helper: the owner's alone before.
            theirs.arsenalOrigins = Chat.origins(madeBy: mine)
            for kind in cards { theirs.approvals.apply(.approvalRequested(kind.card)) }
            rig.host.arsenalSaid(tier, until: tier == "device" ? until : nil, hc)
            let (short, socket) = (AgentRefs.short(target.id), rig.paths.agentSocket.path)
            for kind in cards {
                let id = kind.card.id
                let said: (ok: Bool, text: String)
                switch kind.name {
                case "always": said = await ask("kore_answer", me, socket: socket, ["chat": short, "card": id, "always": true])
                case "question": said = await ask("kore_answer", me, socket: socket, ["chat": short, "card": id, "answers": ["Drop"]])
                default: said = await ask("kore_answer", me, socket: socket, ["chat": short, "card": id, "allow": true])
                }
                let row = "\(cli) \(tier) \(kind.name)"
                let pending = theirs.approvals.pending.contains { $0.id == id }
                if tier == "watch" {
                    #expect(!said.ok && pending, "\(row): \(said.text)")
                } else {
                    #expect(said.ok && !pending, "\(row): \(said.text)")
                    #expect(theirs.transcriptView.entries.contains { $0.text.hasPrefix(kind.line + "\u{201C}") }, "\(row)")
                }
            }
        }
    }
}
