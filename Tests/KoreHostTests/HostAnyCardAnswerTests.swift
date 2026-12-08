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
            // The one line: an agent keeps no wider rule (Edge Cases FC1-1).
            always.alwaysRule = "make test"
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

    /// On the box too: a critical removal on any card, plain or Auto's, Allow or Always, a command
    /// card that doesn't say its command, and an Always rule wider than the line stay the owner's,
    /// at Device (Edge Cases FC1-1, 2026-12-08). The Mac's calls reach the same check.
    @Test(arguments: ["claude", "codex"])
    func aBoxChatNeverAllowsACriticalRemovalOrAWideRule(cli: String) async throws {
        let tool = cli == "claude" ? "Bash" : "commandExecution"
        func card(_ id: String, _ command: String?, rule: String? = nil, auto: Bool = false) -> Approval {
            var card = Approval(id: id, title: "Run \(command ?? "…")", detail: nil, body: command, canAlwaysAllow: true, questions: [])
            card.tool = tool
            card.command = command
            card.alwaysRule = rule
            card.autoStop = auto
            return card
        }
        let rig = try HostRig()
        defer { rig.finish() }
        rig.host.sessionEnv["HOME"] = rig.root.path
        try rig.host.start()
        rig.host.services.backend = { _, _ in BusyStandIn() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: nil))
        let target = try #require(rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: nil))
        let me = try caller(rig, hc)
        let theirs = try #require(rig.host.live(target))
        let cards: [(card: Approval, allow: Bool, said: String)] = [
            (card("k1", "rm -rf ~"), true, "removes the working folder"),
            (card("k2", "rm -rf \(rig.folder.path)", rule: "rm -rf \(rig.folder.path)"), false, "removes the working folder"),
            (card("k3", "sudo rm -rf /usr", auto: true), true, "removes the working folder"),
            (card("k4", nil), true, "doesn't say its command"),
            (card("k5", "git push origin main", rule: "git push *"), false, "wider than this one line"),
            // What it removes Kore can't tell (Edge Cases N1).
            (card("u1", "rm -rf $(echo ~)"), true, "Only you allow this"),
            (card("u2", "rm -rf `pwd`/.."), true, "can't tell what it removes"),
            (card("u3", "rm -rf $X", rule: "rm -rf $X"), false, "can't tell what it removes"),
            (card("u4", "rm -rf \"${UNSET_THING}\"/build"), true, "can't tell what it removes"),
            (card("u5", "rm -f ~/Documents/old/*", auto: true), true, "can't tell what it removes"),
            (card("u6", "ls | xargs rm -rf"), true, "can't tell what it removes"),
            (card("u7", "find $(pwd)/.. -delete"), true, "can't tell what it removes"),
        ]
        for kind in cards { theirs.approvals.apply(.approvalRequested(kind.card)) }
        rig.host.arsenalSaid("device", until: Int64((Date().timeIntervalSince1970 + 3600) * 1000), hc)
        let (short, socket) = (AgentRefs.short(target.id), rig.paths.agentSocket.path)
        for kind in cards {
            let said: (ok: Bool, text: String)
            if kind.allow {
                said = await ask("kore_answer", me, socket: socket, ["chat": short, "card": kind.card.id, "allow": true])
            } else {
                said = await ask("kore_answer", me, socket: socket, ["chat": short, "card": kind.card.id, "always": true])
            }
            #expect(!said.ok && said.text.contains(kind.said), "\(cli) \(kind.card.id): \(said.text)")
        }
        #expect(theirs.approvals.pending.count == cards.count && target.record.alwaysAllowed != true)
        // Removals Kore can tell, inside the folder: the agent's.
        theirs.approvals.apply(.approvalRequested(card("ok1", "rm -rf build/*")))
        theirs.approvals.apply(.approvalRequested(card("ok2", "X=build; rm -rf $X")))
        let ok1 = await ask("kore_answer", me, socket: socket, ["chat": short, "card": "ok1", "allow": true])
        let ok2 = await ask("kore_answer", me, socket: socket, ["chat": short, "card": "ok2", "allow": true])
        #expect(ok1.ok && ok2.ok, "\(cli): \(ok1.text) \(ok2.text)")
    }

    /// An agent's Always allow on a box Claude chat marks every Claude chat in its folder there,
    /// running or not, kept in its record; not Codex's (Edge Cases FC1-2; another folder's: the Mac's test).
    @Test func anAlwaysRuleMarksTheBoxsClaudeChatsInItsFolder() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        rig.host.sessionEnv["HOME"] = rig.root.path
        try rig.host.start()
        rig.host.services.backend = { _, _ in BusyStandIn() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let target = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let sibling = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let codex = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil))
        let me = try caller(rig, hc)
        let theirs = try #require(rig.host.live(target))
        var card = Approval(id: "a1", title: "Run make test", detail: nil, body: "make test", canAlwaysAllow: true, questions: [])
        card.tool = "Bash"
        card.command = "make test"
        card.alwaysRule = "make test"
        theirs.approvals.apply(.approvalRequested(card))
        rig.host.arsenalSaid("own", hc)
        let said = await ask("kore_answer", me, socket: rig.paths.agentSocket.path, ["chat": AgentRefs.short(target.id), "card": "a1", "always": true])
        #expect(said.ok, "\(said.text)")
        #expect(theirs.alwaysAllowed && sibling.record.alwaysAllowed == true && hc.record.alwaysAllowed == true)
        #expect(codex.record.alwaysAllowed != true)
        // Kept: a chat started after reads it from its record.
        #expect(rig.host.live(sibling)?.alwaysAllowed == true)
    }

    /// A box agent's Always rule (0.3.14, Edge Cases FC1-3): recorded on the box with who, at what
    /// tier and when (Claude's beside the folder's settings, Codex's in kore-host's state), listed
    /// in the chat's meta for its Arsenal popup, taken back by a full client's Revoke, and lapsed
    /// once the agent's tier drops.
    @Test(arguments: ["claude", "codex"])
    func aBoxAgentsAlwaysRuleIsRecordedListedRevokedAndLapses(cli: String) async throws {
        func card(_ id: String, _ command: String) -> Approval {
            var card = Approval(id: id, title: "Run \(command)", detail: nil, body: command, canAlwaysAllow: true, questions: [])
            card.tool = cli == "claude" ? "Bash" : "commandExecution"
            card.command = command
            if cli == "claude" { card.alwaysRule = command }
            return card
        }
        let rig = try HostRig()
        defer { rig.finish() }
        rig.host.sessionEnv["HOME"] = rig.root.path
        try rig.host.start()
        rig.host.services.backend = { _, _ in BusyStandIn() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: nil))
        let target = try #require(rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: nil))
        let me = try caller(rig, hc)
        let theirs = try #require(rig.host.live(target))
        let (short, socket) = (AgentRefs.short(target.id), rig.paths.agentSocket.path)
        func kept(_ chat: HostChat? = nil) -> [AgentRules.Rule] {
            cli == "claude" ? AgentRules.claude(folder: rig.folder.path) : AgentRules.codex(chat: (chat ?? target).id, home: rig.paths.state)
        }
        rig.host.arsenalSaid("drive", hc)
        theirs.approvals.apply(.approvalRequested(card("a1", "make test")))
        let said = await ask("kore_answer", me, socket: socket, ["chat": short, "card": "a1", "always": true])
        #expect(said.ok, "\(cli): \(said.text)")
        let rule = try #require(kept().first)
        #expect(rule.rule == "make test" && rule.byChat == hc.id && rule.tier == "drive" && rule.by.hasPrefix("\u{201C}"))
        #expect(HostMeta.meta(target, raise: true).agentRules?.map(\.rule) == ["make test"])

        // A full client (the Mac) takes it back.
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await client.call(target.id, .revokeAgentRule("make test")).ok)
        #expect(kept().first?.revoked == true && HostMeta.meta(target, raise: true).agentRules == nil)

        // Another kept at Workspace (in a chat not told Always allow yet: Codex's isn't shared), then
        // the agent lowered to Window: it lapses.
        let other = try #require(rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: nil))
        try #require(rig.host.live(other)).approvals.apply(.approvalRequested(card("a2", "make lint")))
        let second = await ask("kore_answer", me, socket: socket, ["chat": AgentRefs.short(other.id), "card": "a2", "always": true])
        #expect(second.ok, "\(cli): \(second.text)")
        rig.host.arsenalSaid("own", hc)
        #expect(kept(other).first { $0.rule == "make lint" }?.lapsed == true)
        #expect(HostMeta.meta(other, raise: true).agentRules?.first { $0.rule == "make lint" }?.lapsed == true)
    }
}
