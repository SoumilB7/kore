import Foundation
import Testing

@testable import KoreCore
@testable import KoreUI
@testable import src

/// Arsenal on "Auto asks" cards (the owner, 2026-11-21): another chat's agent at Auto or above,
/// with Window or above, runs one once or Always allows its kind, as the person's
/// buttons do; never a critical removal; another card's Always allow stays the person's.
@MainActor
@Suite("Arsenal: Auto asks cards", .serialized)
struct ArsenalAutoAskTests {
    static let folder = URL(fileURLWithPath: "/tmp/kore-arsenal-auto-asks")

    @MainActor final class Backend: ChatBackend {
        let events: AsyncStream<ChatEvent>
        let sink: AsyncStream<ChatEvent>.Continuation
        var sessionId: String? { "test" }
        var answered: [String] = []

        init() { (events, sink) = AsyncStream.makeStream() }
        func start() async throws {}
        func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool { true }
        func interrupt() async {}
        func respond(to approvalID: String, _ decision: Decision) async { answered.append("\(approvalID) \(decision)") }
        func setMode(_ id: String) async throws {}
        func setPlanMode(_ on: Bool) async {}
        func setModel(_ id: String) async throws {}
        func setEffort(_ level: String) async {}
        func rename(_ title: String) async throws {}
        func stopAgent(_ id: String) async {}
        func agentHistory(_ id: String) async -> [ChatEvent] { [] }
        func fork(message id: String?, text: String) async throws -> ForkStart { .fresh }
        func forkAtEnd() async throws -> ForkStart { .fresh }
        func rollback(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) { ([], false) }
        func earlier() async -> (events: [ChatEvent], more: Bool)? { nil }
        func close() async { sink.finish() }
    }

    /// Kore's hook ask for `command`, as claude sends it in Auto, and its card.
    static func card(_ command: String) throws -> Approval {
        let json = #"{"type":"control_request","request_id":"r-ask","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"\#(command)"},"tool_use_id":"toolu_k","decision_reason_type":"hook","decision_reason":"Kore asks you first.","decision_reason_hook_event":"PreToolUse","decision_reason_hook_source":"settings"}}"#
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        let translator = ClaudeTranslator(folder: folder, sessionId: nil)
        translator.translate(.permissionRequest(PermissionRequest(id: "r-ask", value["request"] ?? .null)))
        return try #require(translator.take().events.compactMap { if case .approvalRequested(let a) = $0 { a } else { nil } }.first)
    }

    /// A chat with a recording CLI, the card up in it.
    func target(_ card: Approval, _ backend: Backend) async -> Chat {
        StorylineSeams.backend = { _, _ in backend }
        let chat = Chat(provider: .claude, folder: Self.folder)
        await chat.start()
        StorylineSeams.backend = nil
        chat.approvals.apply(.approvalRequested(card))
        return chat
    }

    func caller(_ mode: String = "auto") -> Chat {
        let chat = Chat(provider: .claude, folder: Self.folder)
        chat.setMode(mode, remember: false)
        return chat
    }

    /// Until the answer's task reaches the CLI.
    func reached(_ backend: Backend) async {
        for _ in 0..<200 where backend.answered.isEmpty { await Task.yield() }
    }

    func refusal(_ result: Result<String, ArsenalRefusal>) -> String {
        if case .failure(let refusal) = result { return refusal.message }
        return "allowed: \((try? result.get()) ?? "")"
    }

    @Test func runOnceAtWindowAndAboveAnswersAsThePersonsRunOnce() async throws {
        let ask = try Self.card("sudo reboot")
        #expect(ask.autoStop && ask.command == "sudo reboot" && ask.cwd == Self.folder.path)
        // The person's Run once: what the CLI gets.
        let person = Backend()
        let theirs = await target(ask, person)
        theirs.answer(ask, .allow)
        await reached(person)
        #expect(person.answered == ["r-ask allow"])
        for tier in [ArsenalTier.own, .drive, .device] {
            let backend = Backend()
            let chat = await target(ask, backend)
            let agent = caller()
            #expect((try? chat.arsenalAnswer("r-ask", [], deny: false, allow: true, by: agent, tier: tier).get()) == "Ran once.", "\(tier)")
            await reached(backend)
            #expect(backend.answered == person.answered, "\(tier): the same answer as Run once")
            #expect(chat.approvals.pending.isEmpty)
            let short = agent.shortID
            #expect(chat.transcriptView.entries.contains { $0.kind == .notice && $0.text.hasPrefix("Allowed by \u{201C}") && $0.text.contains("(\(short))") && $0.text.hasSuffix(" · sudo reboot") })
            chat.close()
        }
        theirs.close()
    }

    @Test func belowWindowBelowAutoOrACriticalRemovalIsRefused() async throws {
        let ask = try Self.card("sudo reboot")
        let backend = Backend()
        let chat = await target(ask, backend)
        defer { chat.close() }
        for tier in [ArsenalTier.watch, nil] {
            let said = refusal(chat.arsenalAnswer("r-ask", [], deny: false, allow: true, by: caller(), tier: tier))
            #expect(said == "Running a command Auto asks about needs Window or above: this chat has \(tier?.title ?? "Arsenal off").")
            #expect(refusal(chat.arsenalAnswer("r-ask", [], deny: false, always: true, by: caller(), tier: tier)) == said)
        }
        // No chat in Kore: no. (Any mode runs it: the owner, 2026-12-08.)
        #expect(refusal(chat.arsenalAnswer("r-ask", [], deny: false, allow: true, by: nil, tier: .device)) == "Only a chat in Kore runs a command Auto asks about.")
        #expect(chat.approvals.pending.map(\.id) == ["r-ask"] && backend.answered.isEmpty)

        // A forced removal of the working folder, above it, a home folder or a system path: never, at any tier.
        for critical in ["rm -rf ~", "sudo rm -rf /usr", "rm -rf \(Self.folder.path)", "rm -rf /tmp"] {
            let card = try Self.card(critical)
            let other = await target(card, backend)
            for always in [false, true] {
                #expect(
                    refusal(other.arsenalAnswer("r-ask", [], deny: false, allow: !always, always: always, by: caller(), tier: .device))
                        == "Only you allow this: it removes the working folder or one above it, a home folder or a system path.", "\(critical)")
            }
            #expect(other.approvals.pending.count == 1)
            other.close()
        }
        // A card that doesn't say its command (an older box's) isn't run.
        var bare = Approval(id: "r-bare", title: "Auto asks: …", detail: nil, body: nil, canAlwaysAllow: false, questions: [])
        bare.autoStop = true
        bare.tool = "Bash"
        chat.approvals.apply(.approvalRequested(bare))
        #expect(refusal(chat.arsenalAnswer("r-bare", [], deny: false, allow: true, by: caller(), tier: .drive)).hasPrefix("Only you allow this: the card doesn't say"))
        #expect(backend.answered.isEmpty)
    }

    /// An agent's Always allow keeps the one line, as the person's button would for it; a kind
    /// with a `*` is the person's alone (Edge Cases FC1-1, 2026-12-08).
    @Test func alwaysAllowKeepsTheOneLineAndNeverAWildcard() async throws {
        let wide = try Self.card("sudo apt install cowsay")
        #expect(wide.canAlwaysAllow && wide.alwaysRule == "sudo apt install *")
        let refused = Backend()
        let chat = await target(wide, refused)
        #expect(refusal(chat.arsenalAnswer("r-ask", [], deny: false, always: true, by: caller(), tier: .device)) == Chat.wideAlwaysLine)
        #expect(chat.approvals.pending.map(\.id) == ["r-ask"] && refused.answered.isEmpty && !chat.alwaysAllowed)
        chat.close()

        // A kind that is the line itself (a program that runs others): the agent's, as the person's.
        let ask = try Self.card("sudo bash setup.sh")
        #expect(ask.canAlwaysAllow && ask.alwaysRule == "sudo bash setup.sh")
        let person = Backend()
        let theirs = await target(ask, person)
        theirs.answer(ask, .allowAlways)
        await reached(person)
        let backend = Backend()
        let exact = await target(ask, backend)
        let agent = caller()
        #expect((try? exact.arsenalAnswer("r-ask", [], deny: false, always: true, by: agent, tier: .drive).get()) == "Always allowed `sudo bash setup.sh`.")
        await reached(backend)
        #expect(backend.answered == ["r-ask allowAlways"] && backend.answered == person.answered)
        #expect(exact.alwaysAllowed == theirs.alwaysAllowed)
        let short = agent.shortID
        #expect(exact.transcriptView.entries.contains { $0.kind == .notice && $0.text.hasPrefix("Always allowed by \u{201C}") && $0.text.contains("(\(short))") })
        // The rule the CLI keeps in the project's local settings: the card's, from the same request.
        let payload = PermissionDecision.allowRule(try #require(ask.alwaysRule)).payload(
            for: PermissionRequest(id: "r-ask", ["tool_name": "Bash", "input": ["command": "sudo bash setup.sh"]]))
        #expect(payload["updatedPermissions"]?.array?.first?["destination"]?.string == "localSettings")
        #expect(payload["updatedPermissions"]?.array?.first?["rules"]?.array?.first?["ruleContent"]?.string == "sudo bash setup.sh")
        exact.close()
        theirs.close()

        // An Auto-asks card with no Always (the CLI suppressed it): run once only.
        var once = ask
        once = Approval(id: "r-once", title: ask.title, detail: nil, body: nil, canAlwaysAllow: false, questions: [])
        once.autoStop = true
        once.command = "sudo reboot"
        let plainBackend = Backend()
        let plainChat = await target(once, plainBackend)
        defer { plainChat.close() }
        #expect(refusal(plainChat.arsenalAnswer("r-once", [], deny: false, always: true, by: caller(), tier: .device)) == "This card has no Always allow: run it once.")
        // Claude's plain Bash card: its Always keeps the CLI's own suggestions, which the card
        // doesn't say: once only. Codex's with no proposed prefix keeps the line for this session: the agent's.
        var plain = Approval(id: "r-plain", title: "Allow Bash?", detail: nil, body: "ls", canAlwaysAllow: true, questions: [])
        plain.tool = "Bash"
        plain.command = "ls"
        plain.cwd = Self.folder.path
        var codex = plain
        codex = Approval(id: "r-codex", title: "Run command?", detail: nil, body: "ls", canAlwaysAllow: true, questions: [])
        codex.tool = "commandExecution"
        codex.command = "ls"
        codex.cwd = Self.folder.path
        var prefixed = codex
        prefixed = Approval(id: "r-prefix", title: "Run command?", detail: nil, body: "git push", canAlwaysAllow: true, questions: [])
        prefixed.tool = "commandExecution"
        prefixed.command = "git push"
        prefixed.alwaysRule = "git push *"
        for card in [plain, codex, prefixed] { plainChat.approvals.apply(.approvalRequested(card)) }
        #expect(refusal(plainChat.arsenalAnswer("r-plain", [], deny: false, always: true, by: caller(), tier: .device)) == Chat.wideAlwaysLine)
        #expect(refusal(plainChat.arsenalAnswer("r-prefix", [], deny: false, always: true, by: caller(), tier: .device)) == Chat.wideAlwaysLine)
        #expect((try? plainChat.arsenalAnswer("r-codex", [], deny: false, always: true, by: caller(), tier: .device).get()) == "Always allowed.")
        #expect((try? plainChat.arsenalAnswer("r-plain", [], deny: false, allow: true, by: caller(), tier: .device).get()) == "Allowed once.")
        #expect(plainChat.approvals.pending.map(\.id) == ["r-once", "r-prefix"])
    }

    /// Codex's Auto-asks card is its reviewer's denial: Run once is its one retry, never Always,
    /// and a critical-risk denial's card runs nothing.
    @Test func aCodexReviewDenialRunsOnceAndNeverACriticalOne() async throws {
        let chat = Chat(provider: .codex, folder: Self.folder)
        var denied = Approval(id: CodexAutoStops.idPrefix + "rv1", title: "Auto stopped: curl -sI https://example.com", detail: nil, body: nil, canAlwaysAllow: false, questions: [])
        denied.autoStop = true
        denied.tool = "commandExecution"
        denied.command = "curl -sI https://example.com"
        denied.cwd = Self.folder.path
        denied.retryMessage = CodexAutoStops.retry("curl -sI https://example.com")
        var critical = denied
        critical = Approval(id: CodexAutoStops.idPrefix + "rv2", title: "Auto stopped: rm -rf ~", detail: nil, body: nil, canAlwaysAllow: false, questions: [])
        critical.autoStop = true
        critical.allowNote = CodexAutoStops.criticalLine
        for card in [denied, critical] { chat.approvals.apply(.approvalRequested(card)) }
        #expect(refusal(chat.arsenalAnswer(denied.id, [], deny: false, always: true, by: caller(), tier: .drive)) == "This card has no Always allow: run it once.")
        #expect(refusal(chat.arsenalAnswer(critical.id, [], deny: false, allow: true, by: caller(), tier: .device)) == CodexAutoStops.criticalLine)
        #expect((try? chat.arsenalAnswer(denied.id, [], deny: false, allow: true, by: caller(), tier: .drive).get()) == "Ran once.")
        #expect(chat.approvals.pending.map(\.id) == [critical.id])
    }
}
