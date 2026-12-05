import Foundation
import Testing

@testable import KoreCore
@testable import KoreUI
@testable import src

/// Kore's dial is the only thing that compacts a chat early (`CompactionPin`): each launch pins
/// the CLI's own compaction off, Kore turns Claude's on only for the rest of a turn that crossed
/// the real point, and a full context compacts and continues once. Claude is a scripted stand-in
/// speaking claude 2.1.322's stream-json and control requests; Codex's thread config is checked
/// as it's sent. No model runs.
extension HostOverrideTests {
@MainActor
@Suite("Compaction pin: Kore's dial decides", .serialized)
struct CompactionPinTests {
    // MARK: Launch

    @Test func everyClaudeLaunchPinsItsOwnCompactionOff() throws {
        for fast in [nil, true] as [Bool?] {
            var options = ClaudeSession.Options(cwd: URL(fileURLWithPath: "/w"), fastMode: fast)
            options.askHook = "'/k' hook pretool"
            let args = options.arguments
            let at = try #require(args.firstIndex(of: "--settings"))
            let settings = try #require(try JSONSerialization.jsonObject(with: Data(args[at + 1].utf8)) as? [String: Any])
            #expect(settings["autoCompactEnabled"] as? Bool == false && settings["idleCompaction"] as? Bool == false)
            #expect(settings["autoCompactWindow"] as? Int == 1_000_000)
            #expect(settings["hooks"] != nil && (fast == nil || settings["fastMode"] as? Bool == true))
        }
        var helper = ClaudeSession.Options(cwd: URL(fileURLWithPath: "/w"))
        helper.pinCompaction = false
        #expect(!helper.arguments.contains("--settings"))
        #expect(JSONValue.object(CompactionPin.claudeSwitch(true)).compact == #"{"settings":{"autoCompactEnabled":true}}"#)
    }

    @Test func everyCodexThreadPinsItsOwnEarlyCompactionsOff() {
        var options = CodexSession.Options(cwd: URL(fileURLWithPath: "/u/repo"))
        options.compactWindow = 258_400
        let plain = options.thread(["cwd": "/u/repo"])["config"]
        #expect(plain?["model_post_turn_compact_threshold_percent"]?.int == 100)
        #expect(plain?["model_auto_compact_token_limit"]?.int == 258_400 && plain?["projects"] == nil)
        // A restricted folder keeps its untrusted projects beside the pin.
        options.untrusted = true
        options.compactWindow = nil
        let restricted = options.thread(["cwd": "/u/repo"])["config"]
        #expect(restricted?["projects"]?["/u/repo"]?["trust_level"]?.string == "untrusted")
        #expect(restricted?["model_post_turn_compact_threshold_percent"]?.int == 100 && restricted?["model_auto_compact_token_limit"] == nil)
        options.pinCompaction = false
        options.untrusted = false
        #expect(options.thread(["cwd": "/u/repo"])["config"] == nil)
    }

    // MARK: The backstop's order

    @Test func theBackstopGoesOnAtThePointAndOffAfterTheCompactOrTheEnd() {
        var backstop = CompactionBackstop()
        func usage(_ used: Int, _ window: Int? = 967_000, approximate: Bool = false) -> ChatEvent {
            var reading = ContextUsage(used: used, window: window, autoCompacts: false, at: .now)
            reading.approximate = approximate
            return .contextUsage(reading)
        }
        // Between turns, nothing: the chat compacts by itself there.
        #expect(backstop.take(usage(980_000)) == nil)
        #expect(backstop.take(.turnStarted("t1", origin: .user, at: .now)) == nil)
        #expect(backstop.take(usage(500_000)) == nil)
        #expect(backstop.take(usage(990_000, approximate: true)) == nil)
        #expect(backstop.take(usage(970_000, nil)) == nil)
        #expect(backstop.take(usage(967_000)) == .on)
        #expect(backstop.take(usage(975_000)) == nil)
        #expect(backstop.take(.compactionStarted(auto: true)) == nil)
        #expect(backstop.take(.compacted(at: .now, from: 975_000, auto: true)) == .off)
        #expect(backstop.take(.turnFinished("t1", .completed, duration: nil)) == nil)
        // A turn that ends before the CLI compacts: off at its end.
        _ = backstop.take(.turnStarted("t2", origin: .user, at: .now))
        #expect(backstop.take(usage(968_000)) == .on)
        #expect(backstop.take(.turnFinished("t2", .completed, duration: nil)) == .off)
        // The CLI exits while on: nothing is sent to it, and the next process starts off.
        _ = backstop.take(.turnStarted("t3", origin: .user, at: .now))
        #expect(backstop.take(usage(968_000)) == .on)
        #expect(backstop.take(.exited(status: 1)) == nil)
        #expect(!backstop.cliOn)
        #expect(backstop.take(.turnFinished("t3", .interrupted, duration: nil)) == nil)
        _ = backstop.take(.turnStarted("t4", origin: .user, at: .now))
        #expect(backstop.take(usage(969_000)) == .on)
    }

    @Test func theDialOffPointIsTheRingsEnd() {
        let context = ContextStore()
        context.apply(.contextUsage(ContextUsage(used: 960_000, window: 967_000, autoCompacts: false, at: .now)))
        #expect(!context.pastPoint)
        context.apply(.contextUsage(ContextUsage(used: 967_000, window: 967_000, autoCompacts: false, at: .now)))
        #expect(context.pastPoint)
        context.autoCompactAt = 50
        context.apply(.contextUsage(ContextUsage(used: 480_000, window: 967_000, autoCompacts: false, at: .now)))
        #expect(!context.pastPoint)
        context.apply(.contextUsage(ContextUsage(used: 480_000, window: nil, autoCompacts: false, at: .now)))
        context.apply(.contextUsage(ContextUsage(used: 484_000, window: 967_000, autoCompacts: false, at: .now)))
        #expect(context.pastPoint)
    }

    @Test func contextOverflowWordings() {
        for said in [
            "Prompt is too long: 1012000 tokens > 1000000 maximum", "API Error: 400 Input is too long for requested model.",
            "input length and `max_tokens` exceed context limit: 990000 + 32000 > 1000000",
            "Codex ran out of room in the model's context window. Start a new thread or clear earlier history before retrying.",
        ] {
            #expect(ContextOverflow.matches(said), "\(said)")
        }
        for said in ["Rate limit reached", "Prompt is fine", "Compaction failed"] { #expect(!ContextOverflow.matches(said)) }
    }

    // MARK: A scripted Claude, end to end

    static let script = #"""
        #!/usr/bin/env python3
        import json, os, sys, time
        argv = sys.argv[1:]
        def log(o):
            with open(os.environ["LOG"], "a") as f: f.write(json.dumps(o) + "\n")
        def say(o): print(json.dumps(o), flush=True)
        settings = json.loads(argv[argv.index("--settings") + 1]) if "--settings" in argv else {}
        auto = settings.get("autoCompactEnabled", True)
        pid = os.getpid()
        log({"launch": pid, "settings": settings})
        tokens = 400000
        inbox = []
        def control(m):
            global auto
            rid, req = m["request_id"], m["request"]
            response = {}
            if req.get("subtype") == "apply_flag_settings" and "autoCompactEnabled" in req.get("settings", {}):
                auto = req["settings"]["autoCompactEnabled"]
                log({"auto": auto, "pid": pid})
            if req.get("subtype") == "get_context_usage":
                response = {"totalTokens": tokens, "maxTokens": 1000000, "isAutoCompactEnabled": auto}
                if auto: response["autoCompactThreshold"] = 967000
            say({"type": "control_response", "response": {"subtype": "success", "request_id": rid, "response": response}})
        def read():
            line = sys.stdin.readline()
            if not line: sys.exit(0)
            return json.loads(line)
        def compact(trigger):
            global tokens
            say({"type": "system", "subtype": "status", "status": "compacting", "session_id": "s"})
            log({"compacted": trigger, "from": tokens, "pid": pid})
            say({"type": "system", "subtype": "compact_boundary", "compact_metadata": {"trigger": trigger, "pre_tokens": tokens}, "session_id": "s"})
            tokens = 20000
            say({"type": "system", "subtype": "status", "status": None, "compact_result": "success", "session_id": "s"})
        def result(error=None):
            say({"type": "result", "subtype": "success", "is_error": error is not None, "result": error or "done", "session_id": "s", "duration_ms": 1})
        def turn_get():
            try:
                with open(os.environ["TURN"]) as f: return int(f.read())
            except Exception: return 0
        n = 0
        while True:
            m = inbox.pop(0) if inbox else read()
            if m.get("type") == "control_request": control(m); continue
            if m.get("type") != "user": continue
            content = m["message"]["content"]
            text = content if isinstance(content, str) else [b.get("text", "") for b in content if b.get("type") == "text"][-1]
            log({"message": text, "pid": pid})
            say({"type": "system", "subtype": "init", "session_id": "s", "model": "claude-opus-5-5", "permissionMode": "default", "tools": [], "cwd": os.getcwd()})
            if text.startswith("/compact"):
                compact("manual"); result(); continue
            with open(os.environ["SCRIPT"]) as f: turns = json.load(f)
            turn = turn_get()
            steps = turns[turn] if turn < len(turns) else [{"text": "OK."}]
            with open(os.environ["TURN"], "w") as f: f.write(str(turn + 1))
            overflowed = False
            for step in steps:
                n += 1
                if "usage" in step:
                    tokens = step["usage"]
                    say({"type": "assistant", "message": {"id": f"m{n}", "role": "assistant", "model": "claude-opus-5-5", "content": [{"type": "text", "text": f"step {n}"}], "usage": {"input_tokens": tokens, "output_tokens": 0, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0}}, "parent_tool_use_id": None, "session_id": "s"})
                elif "awaitAuto" in step:
                    end = time.time() + 10
                    while not auto and time.time() < end:
                        m = read()
                        if m.get("type") == "control_request": control(m)
                        else: inbox.append(m)
                elif "compactIfAuto" in step:
                    if auto: compact("auto")
                elif "exit" in step:
                    log({"exit": pid}); sys.exit(step["exit"])
                elif "overflow" in step:
                    overflowed = True
                else:
                    say({"type": "assistant", "message": {"id": f"m{n}", "role": "assistant", "content": [{"type": "text", "text": step["text"]}]}, "parent_tool_use_id": None, "session_id": "s"})
            result("Prompt is too long: 1012000 tokens > 1000000 maximum" if overflowed else None)
        """#

    @MainActor final class Rig {
        let root: URL
        let folder: URL
        let log: URL
        var chat: Chat!

        init(_ turns: [[[String: Any]]]) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("compaction-pin-\(UUID().uuidString.prefix(8))").resolvingSymlinksInPath()
            folder = root.appendingPathComponent("app")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let fake = root.appendingPathComponent("claude")
            try CompactionPinTests.script.write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
            log = root.appendingPathComponent("log")
            let script = root.appendingPathComponent("script.json")
            try JSONSerialization.data(withJSONObject: turns).write(to: script)
            CLIExecutable.standIns.value = ["claude": .init(executable: fake, environment: ["LOG": log.path, "SCRIPT": script.path, "TURN": root.appendingPathComponent("turn").path, "HOME": root.path])]
            StorylineSeams.backend = { _, options in ClaudeBackend(options) }
            chat = Chat(provider: .claude, folder: folder)
            chat.setAutoCompact(nil)
        }

        var lines: [[String: Any]] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
                .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        var messages: [String] { lines.compactMap { $0["message"] as? String } }
        var notices: [String] {
            chat.transcript.drawNow()
            return chat.transcript.entries.filter { $0.kind == .notice }.map(\.text)
        }
        /// What happened, in order: launches, the CLI's auto-compact switched, its compactions.
        var order: [String] {
            lines.compactMap { line in
                if line["launch"] != nil { return "launch(auto: \((line["settings"] as? [String: Any])?["autoCompactEnabled"] as? Bool ?? true))" }
                if let on = line["auto"] as? Bool { return on ? "on" : "off" }
                if let how = line["compacted"] as? String { return "compacted(\(how))" }
                if line["exit"] != nil { return "exit" }
                if let text = line["message"] as? String { return "message(\(text))" }
                return nil
            }
        }

        func send(_ text: String) { #expect(chat.sendFromLink(text)) }
        var failures: [String] { CompactionPinTests.failures(chat) }

        func finish() {
            chat?.close()
            StorylineSeams.backend = nil
            CLIExecutable.standIns.value = [:]
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// The lines the chat's failed turns end on.
    static func failures(_ chat: Chat) -> [String] {
        chat.transcript.log.turns.values.compactMap { if case .failed(let line) = $0.outcome { line } else { nil } }
    }

    static func until(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out: \(what)")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aTurnCrossingThePointCompactsThenTheCLIsOwnGoesOffAgain() async throws {
        let rig = try Rig([[["usage": 500_000], ["usage": 970_000], ["awaitAuto": true], ["compactIfAuto": true], ["usage": 40_000], ["text": "Done."]]])
        defer { rig.finish() }
        rig.send("go")
        try await Self.until("the CLI's own back off") { rig.order.last == "off" && !rig.chat.status.isRunning }
        #expect(rig.order == ["launch(auto: false)", "message(go)", "on", "compacted(auto)", "off"], "\(rig.order)")
        #expect(rig.chat.context.usage?.used == 40_000 && !rig.chat.context.compacting)
        #expect(rig.messages == ["go"])
    }

    @Test func aTurnEndingPastThePointIsCompactedByKoreAndGoesOn() async throws {
        // The CLI never got to its next step: Kore's dial is off, so the ring's end is the point.
        let rig = try Rig([[["usage": 970_000], ["text": "Done."]], [["text": "Went on."]]])
        defer { rig.finish() }
        rig.send("go")
        try await Self.until("Kore's own compaction and its Continue") { rig.messages == ["go", "/compact", "Continue"] && !rig.chat.status.isRunning }
        // Its own went on as the turn crossed, and off as it ended (the off and Kore's /compact
        // go out together); the CLI never compacted by itself.
        try await Self.until("the CLI's own back off") { rig.order.contains("off") }
        let order = rig.order
        #expect(order.firstIndex(of: "on") ?? .max < order.firstIndex(of: "off") ?? -1, "\(order)")
        #expect(order.contains("compacted(manual)") && !order.contains("compacted(auto)"), "\(order)")
    }

    @Test func theCLIExitingWhileItsOwnIsOnStartsOffAndCanGoOnAgain() async throws {
        let rig = try Rig([
            [["usage": 970_000], ["awaitAuto": true], ["exit": 3]],
            [["usage": 980_000], ["awaitAuto": true], ["compactIfAuto": true], ["usage": 30_000], ["text": "Done."]],
        ])
        defer { rig.finish() }
        rig.send("go")
        try await Self.until("the CLI's exit") { rig.order.contains("exit") && !rig.chat.status.isRunning }
        rig.send("again")
        try await Self.until("the second process's own back off") { rig.order.filter { $0 == "off" }.count == 1 && !rig.chat.status.isRunning }
        #expect(
            rig.order == ["launch(auto: false)", "message(go)", "on", "exit", "launch(auto: false)", "message(again)", "on", "compacted(auto)", "off"],
            "\(rig.order)")
        // Nothing went to the process that was gone: each switch is the live one's.
        let pids = rig.lines.compactMap { $0["launch"] as? Int }
        #expect(pids.count == 2 && rig.lines.filter { $0["auto"] as? Bool == false }.allSatisfy { $0["pid"] as? Int == pids[1] })
    }

    @Test func aFullContextCompactsAndContinuesOnceInPlainWords() async throws {
        let rig = try Rig([[["usage": 600_000], ["overflow": true]], [["overflow": true]]])
        defer { rig.finish() }
        rig.send("go")
        try await Self.until("compacted, continued, and full again") {
            rig.messages == ["go", "/compact", "Continue"] && !rig.chat.status.isRunning && rig.failures == [ContextOverflow.stillFull]
        }
        // Nothing more went: a message sent now is the next thing the CLI hears.
        rig.send("after")
        try await Self.until("the next message") { rig.messages.count == 4 && !rig.chat.status.isRunning }
        #expect(rig.messages == ["go", "/compact", "Continue", "after"], "once only")
        #expect(rig.notices.contains(ContextOverflow.line))
        rig.chat.transcript.drawNow()
        #expect(rig.failures == [ContextOverflow.stillFull], "\(rig.failures)")
        #expect(!rig.chat.transcript.entries.contains { $0.text.contains("Prompt is too long") }, "never the CLI's own line")
    }

    // MARK: Kore's /compact ends with a result of its own

    /// Claude ends Kore's /compact with a result after its boundary and summary
    /// (cassettes/claude-compact.jsonl). The chat's "Continue" goes as the boundary comes, so its
    /// turn may open before that result is read: the result ends the compaction, not that turn.
    @Test func koresCompactResultEndsNoTurnSentAfterItsBoundary() throws {
        let t = ClaudeTranslator(folder: URL(fileURLWithPath: "/tmp/compaction-pin"), sessionId: "s")
        t.compactSent()
        _ = try ActiveCommandsTests.claude(t, [Self.compacting, Self.boundary])
        t.openTurn(.user)
        let opened = t.take().events.compactMap { if case .turnStarted(let id, .user, _) = $0 { id } else { nil } }
        #expect(opened.count == 1)
        let compactEnd = try ActiveCommandsTests.claude(t, [Self.result(nil)])
        #expect(!compactEnd.contains { if case .turnFinished = $0 { true } else { false } }, "\(compactEnd)")
        let full = "Prompt is too long: 1012000 tokens > 1000000 maximum"
        let turnEnd = try ActiveCommandsTests.claude(t, [Self.result(full)])
        #expect(turnEnd.contains { if case .turnFinished(let id, .failed(full), _) = $0 { id == opened.first } else { false } }, "\(turnEnd)")
    }

    /// Read before the next message opens its turn, the result ends no turn either, and the next
    /// result is that message's.
    @Test func koresCompactResultReadFirstLeavesTheNextTurnItsOwn() throws {
        let t = ClaudeTranslator(folder: URL(fileURLWithPath: "/tmp/compaction-pin"), sessionId: "s")
        t.compactSent()
        let compactEnd = try ActiveCommandsTests.claude(t, [Self.compacting, Self.boundary, Self.result(nil)])
        #expect(compactEnd.contains { if case .turnFinished(nil, .completed, _) = $0 { true } else { false } }, "\(compactEnd)")
        t.openTurn(.user)
        let opened = t.take().events.compactMap { if case .turnStarted(let id, .user, _) = $0 { id } else { nil } }
        let turnEnd = try ActiveCommandsTests.claude(t, [Self.result(nil)])
        #expect(turnEnd.contains { if case .turnFinished(let id, .completed, _) = $0 { id == opened.first } else { false } }, "\(turnEnd)")
    }

    static let compacting = #"{"type":"system","subtype":"status","status":"compacting","session_id":"s"}"#
    static let boundary = #"{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"manual","pre_tokens":990000},"session_id":"s"}"#
    static func result(_ error: String?) -> String {
        #"{"type":"result","subtype":"success","is_error":"# + (error == nil ? "false" : "true") + #","result":""# + (error ?? "done")
            + #"","session_id":"s","duration_ms":1}"#
    }

    // MARK: Both CLIs: the chat's rescue

    @Test(arguments: ["claude", "codex"])
    func theRescueIsTheChatsForBothCLIs(_ cli: String) async throws {
        let stub = Stub()
        StorylineSeams.backend = { _, _ in stub }
        defer { StorylineSeams.backend = nil }
        let chat = Chat(provider: try #require(Registry.provider(cli)), folder: URL(fileURLWithPath: "/tmp/compaction-pin-\(cli)"))
        defer { chat.close() }
        chat.setAutoCompact(nil)
        let said = cli == "codex"
            ? "Codex ran out of room in the model's context window. Start a new thread or clear earlier history before retrying."
            : "Prompt is too long: 1012000 tokens > 1000000 maximum"
        #expect(chat.sendFromLink("go"))
        try await Self.until("sent") { stub.sent == ["go"] }
        stub.emit(.sessionIdentified("s"))
        stub.emit(.turnStarted("t1", origin: .user, at: .now))
        stub.emit(.turnFinished("t1", .failed(said), duration: nil))
        try await Self.until("compacted") { stub.compacts == 1 }
        stub.emit(.compactionStarted(auto: false))
        stub.emit(.compacted(at: .now, from: 990_000, auto: false))
        try await Self.until("continued") { stub.sent == ["go", "Continue"] }
        stub.emit(.turnStarted("t2", origin: .user, at: .now))
        stub.emit(.turnFinished("t2", .failed(said), duration: nil))
        try await Task.sleep(for: .milliseconds(50))
        #expect(stub.compacts == 1 && stub.sent == ["go", "Continue"], "once only")
        chat.transcript.drawNow()
        let notices = chat.transcript.entries.filter { $0.kind == .notice }.map(\.text)
        #expect(notices == [ContextOverflow.line], "\(notices)")
        #expect(Self.failures(chat) == [ContextOverflow.stillFull], "\(Self.failures(chat))")
        #expect(!chat.transcript.entries.contains { $0.text.contains(said) })
        // The user's next turn may be rescued again.
        #expect(chat.sendFromLink("next"))
        try await Self.until("sent") { stub.sent.count == 3 }
        stub.emit(.turnStarted("t3", origin: .user, at: .now))
        stub.emit(.turnFinished("t3", .failed(said), duration: nil))
        try await Self.until("compacted again") { stub.compacts == 2 }
    }

    @MainActor final class Stub: ChatBackend {
        let events: AsyncStream<ChatEvent>
        let sink: AsyncStream<ChatEvent>.Continuation
        var sessionId: String? { "s" }
        var sent: [String] = []
        var compacts = 0
        init() { (events, sink) = AsyncStream.makeStream() }
        func emit(_ event: ChatEvent) { sink.yield(event) }
        func start() async throws {}
        func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
            sent.append(text)
            return true
        }
        func compact(instructions: String) async throws { compacts += 1 }
        func interrupt() async {}
        func respond(to approvalID: String, _ decision: Decision) async {}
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
}
}
