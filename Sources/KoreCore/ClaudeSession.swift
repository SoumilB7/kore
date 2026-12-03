import Foundation

/// One long-lived `claude` process driving one conversation, spoken to the same way the
/// Claude Agent SDK does it (which is what t3code uses under the hood):
///
///     claude -p --input-format stream-json --output-format stream-json --verbose
///            --include-partial-messages --permission-prompt-tool stdio
///
/// stdin and stdout carry newline-delimited JSON. Besides conversation messages, both
/// directions carry control traffic:
///   us → CLI   control_request  {initialize | interrupt | set_permission_mode | set_model}
///   CLI → us   control_response (answers to the above)
///   CLI → us   control_request  {can_use_tool}  → we reply with a control_response
///   CLI → us   control_cancel_request           (a pending can_use_tool was withdrawn)
public actor ClaudeSession {
    public enum PermissionMode: String, Sendable, CaseIterable {
        case `default`, acceptEdits, plan, auto, dontAsk, bypassPermissions
    }

    /// claude refuses every bypass flag as root (`--allow-dangerously-skip-permissions` too), unless
    /// `IS_SANDBOX` says it's in a sandbox. Read once.
    public static let bypassRefusedAsRoot = getuid() == 0 && ProcessInfo.processInfo.environment["IS_SANDBOX"] == nil

    public struct Options: Sendable {
        public var cwd: URL
        public var model: String?
        public var effort: String?
        public var permissionMode: PermissionMode
        /// Explicit session choice; nil leaves the CLI's settings alone. True is only passed
        /// after the user enables fast mode. Availability is never probed by enabling it.
        public var fastMode: Bool?
        /// Session id from a previous `SessionInfo`, to continue that conversation.
        public var resume: String?
        public var thinkingSummaries: Bool
        /// Explicit binary path; otherwise resolved from the login shell's PATH.
        public var executable: URL?
        public var extraArgs: [String]
        public var environment: [String: String]
        /// Put at the front of PATH (where `kore` is, `KoreReach`).
        public var pathFirst: String?
        /// The CLI's `switchModelsOnFlag`: a turn the model's safeguards refuse goes again on the
        /// CLI's fallback model. Nil leaves the user's settings to say.
        public var switchModelsOnFlag: Bool?
        /// The shell command of Kore's PreToolUse hook (`'<kore>' hook pretool`), its path quoted.
        public var askHook: String?
        /// Launched with `--allow-dangerously-skip-permissions`, so `set_permission_mode`
        /// bypassPermissions works in place, mid-turn too (claude 2.1.318 refuses it otherwise).
        /// Never as root: the CLI won't start with any bypass flag then.
        public var allowBypass = false
        /// The CLI's own compaction pinned (`CompactionPin`): auto-compact and idle compaction off,
        /// the window at its largest. Off only for a process that never runs a chat's turns.
        public var pinCompaction = true

        public init(
            cwd: URL,
            model: String? = nil,
            effort: String? = nil,
            permissionMode: PermissionMode = .default,
            fastMode: Bool? = nil,
            resume: String? = nil,
            thinkingSummaries: Bool = true,
            executable: URL? = nil,
            extraArgs: [String] = [],
            environment: [String: String] = [:]
        ) {
            self.cwd = cwd
            self.model = model
            self.effort = effort
            self.permissionMode = permissionMode
            self.fastMode = fastMode
            self.resume = resume
            self.thinkingSummaries = thinkingSummaries
            self.executable = executable
            self.extraArgs = extraArgs
            self.environment = environment
        }

        var arguments: [String] {
            var args = [
                "-p",
                "--input-format", "stream-json",
                "--output-format", "stream-json",
                "--verbose",
                "--include-partial-messages",
                // Each user message is echoed where the CLI takes it: mid-turn for one sent while a
                // turn runs (it joins at the next tool boundary), or as its own turn.
                "--replay-user-messages",
                "--permission-prompt-tool", "stdio",
                "--permission-mode", permissionMode.rawValue,
            ]
            // Full access (bypassPermissions) can be switched to in place only in a process launched
            // with this flag; it starts in `permissionMode` all the same.
            if permissionMode == .bypassPermissions || allowBypass { args.append("--allow-dangerously-skip-permissions") }
            if let model { args += ["--model", model] }
            if let effort { args += ["--effort", effort] }
            if let resume { args += ["--resume", resume] }
            // Flag settings: over the user's own, for this process only.
            var settings: [String] = []
            if let fastMode { settings.append(#""fastMode":\#(fastMode)"#) }
            if let switchModelsOnFlag { settings.append(#""switchModelsOnFlag":\#(switchModelsOnFlag)"#) }
            // Kore's hook (`kore hook pretool --once …`): a PreToolUse hook for this process only,
            // never a settings file, and only while a Run once pass is open in Auto.
            if let askHook, let command = try? JSONEncoder().encode(askHook), let quoted = String(data: command, encoding: .utf8) {
                settings.append(#""hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":\#(quoted)}]}]}"#)
            }
            if pinCompaction { settings += CompactionPin.claudeLaunch }
            if !settings.isEmpty { args += ["--settings", "{" + settings.joined(separator: ",") + "}"] }
            if thinkingSummaries { args += ["--thinking-display", "summarized"] }
            return args + extraArgs
        }
    }

    public enum Failure: Error, CustomStringConvertible {
        case notRunning
        case controlError(String)

        public var description: String {
            switch self {
            case .notRunning: "the claude CLI isn't running"
            case .controlError(let message): "claude control request failed: \(message)"
            }
        }
    }

    public nonisolated let events: AsyncStream<ClaudeEvent>
    private let sink: AsyncStream<ClaudeEvent>.Continuation
    private let options: Options
    private var io: StdioProcess?
    /// The login's account file it started with (`$CLAUDE_CONFIG_DIR/.claude.json`, else
    /// `~/.claude.json`): who it runs as, read but never written.
    public private(set) var accountFile: URL?
    private var pending: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var running = false
    /// What it wrote before it was up (stderr, and stdout that isn't a message): why it ended,
    /// when it ends at once. Bounded; dropped once it's up.
    private var startOutput: String? = ""
    private var exitStatus: Int32?

    /// Latest session id; changes when the CLI forks a resumed session.
    public private(set) var sessionId: String?
    /// The `initialize` response: slash commands, models, account info, etc.
    public private(set) var capabilities: JSONValue = .null
    /// Fast mode from `initialize`. Each turn's `result` reports the current state again.
    public private(set) var fastMode: ClaudeFastMode?

    /// Spawns the CLI and completes the initialize handshake.
    public static func start(_ options: Options) async throws -> ClaudeSession {
        let session = ClaudeSession(options)
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await session.launch()
                try Task.checkCancellation()
            } onCancel: {
                Task { _ = await session.close(waiting: .seconds(6)) }
            }
            return session
        } catch {
            if !(await session.close(waiting: .seconds(6))), let pending = await session.pendingShutdown { throw pending }
            throw error
        }
    }

    private init(_ options: Options) {
        self.options = options
        (events, sink) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    // MARK: - Public API

    /// Queues a user message. Messages sent mid-turn are picked up by the CLI as it goes.
    /// `uuid` stamps it: the CLI keeps it for the message's echo and `command_lifecycle`.
    public func send(_ text: String, uuid: String? = nil) throws {
        try send(content: .string(text), uuid: uuid)
    }

    /// `content` is a string or an array of Anthropic content blocks (text, image, ...).
    public func send(content: JSONValue, uuid: String? = nil) throws {
        var message: [String: JSONValue] = [
            "type": "user",
            "message": ["role": "user", "content": content],
            "parent_tool_use_id": nil,
            "session_id": .string(sessionId ?? ""),
        ]
        if let uuid { message["uuid"] = .string(uuid) }
        try write(.object(message))
    }

    public func respond(to request: PermissionRequest, _ decision: PermissionDecision) throws {
        try write([
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": .string(request.id),
                "response": decision.payload(for: request),
            ],
        ])
    }

    /// Stops the current turn. The process stays up; a `result` event follows. `cancelQueued` also
    /// drops uuid-stamped messages still waiting (otherwise the CLI runs them as the next turn).
    public func interrupt(cancelQueued: Bool = false) async throws {
        try await control("interrupt", cancelQueued ? ["cancel_queued": true] : [:])
    }

    public func setPermissionMode(_ mode: PermissionMode) async throws {
        try await control("set_permission_mode", ["mode": .string(mode.rawValue)])
    }

    /// `nil` resets to the default model.
    public func setModel(_ model: String?) async throws {
        try await control("set_model", ["model": model.map(JSONValue.string) ?? nil])
    }

    /// "low", "medium", "high", "xhigh", "max". Applies from the next request.
    public func setEffort(_ level: String) async throws {
        try await control("apply_flag_settings", ["settings": ["effortLevel": .string(level)]])
    }

    /// The CLI's own auto-compact, on or off in place (`CompactionPin`): Kore's backstop for the
    /// rest of a turn that crossed the CLI's point. Every launch starts with it off.
    public func setAutoCompact(_ on: Bool) async throws {
        try await control("apply_flag_settings", CompactionPin.claudeSwitch(on))
    }

    /// Kore's ask-list hook in the flag settings, for this process only: on (`command`) while the
    /// chat is in Auto, off (nil) otherwise, so other modes run no hook at all.
    public func setAskHook(_ command: String?) async throws {
        let hooks: JSONValue = command.map { ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": .string($0)]]]]] } ?? .null
        try await control("apply_flag_settings", ["settings": ["hooks": hooks]])
    }

    /// `crossSessionInbound` as a flag setting, for this process only: `accept`, `refuse`, or nil
    /// to clear it (the user's own settings and the mode decide again).
    public func setCrossSessionInbound(_ value: String?) async throws {
        try await control("apply_flag_settings", ["settings": ["crossSessionInbound": value.map(JSONValue.string) ?? .null]])
    }

    /// Fast mode, from the next request. The CLI says whether it took (`result`'s `fast_mode_state`).
    public func setFastMode(_ on: Bool) async throws {
        try await control("apply_flag_settings", Self.fastModeFields(on))
    }

    nonisolated static func fastModeFields(_ on: Bool) -> [String: JSONValue] {
        ["settings": ["fastMode": .bool(on)]]
    }

    /// Asks the CLI to name the session from `description` (e.g. the first prompt) and saves it
    /// as the session's AI title, as the VS Code extension does.
    public func generateTitle(from description: String) async throws -> String? {
        try await control("generate_session_title", ["description": .string(description), "persist": true])["title"]?
            .string
    }

    /// A user rename; saved as the session's custom title.
    public func rename(_ title: String) async throws {
        try await control("rename_session", ["title": .string(title), "source": "host"])
    }

    /// Stops one task (its `task_started` task id): a sub-agent, a shell, a monitor, also one in
    /// the foreground.
    public func stopTask(_ taskId: String) async throws {
        try await control("stop_task", ["task_id": .string(taskId)])
    }

    /// Whether a `stop_task` refusal says the task had already ended ("Task … is not running
    /// (status: completed)", "No task found with ID: …").
    public nonisolated static func alreadyEnded(_ error: any Error) -> Bool {
        guard case Failure.controlError(let message) = error else { return false }
        return message.contains("is not running") || message.hasPrefix("No task found")
    }

    /// Sends the foreground task started by the call `toolUseId` to the background (Ctrl+B): the
    /// call returns, the task runs on. False when nothing of it ran in the foreground.
    public func backgroundTask(toolUseId: String) async throws -> Bool {
        try await control("background_tasks", ["tool_use_id": .string(toolUseId)])["backgrounded"]?.bool ?? false
    }

    /// The end of a shell's or a Monitor's output, at most its last 8 KiB, running or ended.
    public func taskOutput(_ taskId: String) async throws -> String {
        try await control("get_task_output", ["task_id": .string(taskId)])["output"]?.string ?? ""
    }

    /// Effective settings; `applied.model` and `applied.effort` are what the next turn uses.
    /// How full the context is: `totalTokens`, `maxTokens` (the window), `autoCompactThreshold`,
    /// `isAutoCompactEnabled`, by category. "summary" answers from the last response's usage and
    /// local estimates, without token-count calls. Works before the first message.
    public func contextUsage() async throws -> JSONValue {
        try await control("get_context_usage", ["detail": "summary"])
    }

    /// The models the CLI offers now, as `initialize` lists them (`list_models`: no turn).
    public func listModels() async throws -> [JSONValue] {
        try await control("list_models")["models"]?.array ?? []
    }

    public func settings() async throws -> JSONValue {
        try await control("get_settings")
    }

    /// Turns the CLI's Remote Control on or off: the session can then be continued from
    /// claude.ai/code or the Claude app, signed in to the same account. On answers
    /// `session_url` and `bridge_session_id`; `reattach` continues an earlier one of those.
    /// The link's state follows as `system/bridge_state`.
    @discardableResult
    public func setRemoteControl(_ on: Bool, reattach: String? = nil) async throws -> JSONValue {
        try await control("remote_control", Self.remoteControl(on, reattach: reattach))
    }

    /// The `remote_control` request's fields.
    nonisolated static func remoteControl(_ on: Bool, reattach: String?) -> [String: JSONValue] {
        var fields: [String: JSONValue] = ["enabled": .bool(on)]
        if on, let reattach { fields["reattach_session_id"] = .string(reattach) }
        return fields
    }

    /// The plan's limits (`rate_limits`, `subscription_type`, `rate_limits_available`), without
    /// the behaviour breakdown, which takes seconds more. Experimental in the CLI.
    public func usage() async throws -> JSONValue {
        try await control("get_usage", ["skip_behaviors": true])
    }

    /// Starts a sign-in (`claude_authenticate`): `loginWithClaudeAi` and any other field the
    /// method sends. Answers `{manualUrl, automaticUrl}`; the CLI opens no browser.
    public func authenticate(_ fields: [String: JSONValue]) async throws -> JSONValue {
        try await control("claude_authenticate", fields)
    }

    /// Delivers a pasted code only to the CLI that started this sign-in.
    public func submitSignIn(_ code: LoginCallback.Code) async throws {
        _ = try await control("claude_oauth_callback", ["authorizationCode": .string(code.authorizationCode), "state": .string(code.state)])
    }

    /// Waits for the sign-in started above to finish in the browser; answers `{account}`.
    public func waitForSignIn() async throws -> JSONValue {
        try await control("claude_oauth_wait_for_completion")
    }

    /// Ends the process.
    public func close() {
        closeAsked = true
        guard running else { return }
        io?.close()
    }

    /// Closes, then waits up to `limit` for the CLI's own process (not what it started) to exit,
    /// so nothing it writes as it goes is missed, and it never overlaps the next one.
    public func close(awaitingExit limit: Duration) async {
        close()
        guard let io else { return }
        let until = ContinuousClock.now + limit
        while io.isRunning, ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// A forced account change cannot start another CLI until this child has exited.
    public func close(waiting limit: Duration) async -> Bool {
        io?.prepareOwnedClose()
        close()
        guard let io else { return true }
        return await io.waitForExit(within: limit)
    }

    private var pendingShutdown: PendingCLIShutdown? { io.map(PendingCLIShutdown.init) }

    /// The process's id, for the session log.
    public var processId: Int32? { io?.pid }
    /// How the process ended, once it has.
    public var processEnd: ProcessEnd? { io?.end }
    /// Kore asked it to end (`close()`), so its exit was expected.
    public private(set) var closeAsked = false

    /// Where Claude keeps the account it runs as, for this environment.
    static func accountFile(_ environment: [String: String]) -> URL {
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir).appendingPathComponent(".claude.json")
        }
        let home = environment["HOME"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".claude.json")
    }

    // MARK: - Process lifecycle

    private func launch() async throws {
        let resolved = try await CLIExecutable.resolve("claude", override: options.executable)
        try Task.checkCancellation()
        let environment = KoreReach.environment(resolved.environment, options.environment, pathFirst: options.pathFirst)
        accountFile = Self.accountFile(environment)
        let io = try StdioProcess(
            executable: resolved.url,
            arguments: options.arguments,
            cwd: options.cwd,
            environment: environment)
        self.io = io
        running = true

        // Holds the session alive for as long as the process runs.
        Task {
            for await output in io.output {
                switch output {
                case .line(let line): handle(line: line)
                case .stderr(let text):
                    noteStart(text)
                    sink.yield(.stderr(text))
                case .exited(let status): didExit(status: status)
                }
            }
        }

        do {
            capabilities = try await control("initialize")
        } catch Failure.notRunning where !running {
            throw CLIExecutable.ExitedAtStart(name: "claude", status: exitStatus ?? -1, output: startOutput ?? "")
        }
        startOutput = nil
        fastMode = ClaudeFastMode(capabilities)
    }

    private func noteStart(_ text: String) {
        guard let output = startOutput, output.utf8.count < 4096 else { return }
        startOutput = output + text
    }

    private func didExit(status: Int32) {
        exitStatus = status
        running = false
        let waiting = pending
        pending = [:]
        for continuation in waiting.values { continuation.resume(throwing: Failure.notRunning) }
        sink.yield(.exited(status: status))
        sink.finish()
    }

    // MARK: - Wire

    /// Stream deltas Kore has no use for: a tool's input streaming in (a long Write sends
    /// thousands) and thinking signatures. Matched on the raw line, with the quotes JSON never
    /// leaves unescaped inside a string, so no text can match; and only on a delta's own line,
    /// as a tool's input object (a permission request's) could hold the same keys.
    private static let deltaLine = Data(#"{"type":"stream_event","event":{"type":"content_block_delta","#.utf8)
    private static let quietDeltas = ["\"delta\":{\"type\":\"input_json_delta\"", "\"delta\":{\"type\":\"signature_delta\""]
        .map { Data($0.utf8) }
    nonisolated static func isQuietDelta(_ line: Data) -> Bool {
        line.starts(with: deltaLine) && quietDeltas.contains { line.range(of: $0) != nil }
    }
    /// The last one passed on: one each half second still says the CLI is working (the stall
    /// watchdog, a retry clearing); the rest are dropped before they're parsed.
    private var quietDeltaAt: ContinuousClock.Instant?

    private func handle(line: Data) {
        if Self.isQuietDelta(line) {
            let now = ContinuousClock.now
            if let last = quietDeltaAt, now - last < .milliseconds(500) { return }
            quietDeltaAt = now
        }
        guard let message = try? JSONValue.parse(line) else {
            noteStart(String(decoding: line, as: UTF8.self) + "\n")
            sink.yield(.stderr("unparseable stdout line: \(String(decoding: line, as: UTF8.self))\n"))
            return
        }
        if startOutput != nil, message["type"]?.string == "result" { noteStart(String(decoding: line, as: UTF8.self) + "\n") }

        switch message["type"]?.string {
        case "control_response":
            let response = message["response"]
            guard let id = response?["request_id"]?.string, let continuation = pending.removeValue(forKey: id) else {
                return
            }
            if response?["subtype"]?.string == "error" {
                continuation.resume(throwing: Failure.controlError(response?["error"]?.string ?? "unknown error"))
            } else {
                continuation.resume(returning: response?["response"] ?? .null)
            }

        case "control_request":
            let id = message["request_id"]?.string ?? ""
            let request = message["request"] ?? .null
            if request["subtype"]?.string == "can_use_tool" {
                sink.yield(.permissionRequest(PermissionRequest(id: id, request)))
            } else {
                // hook_callback, mcp_message, ...: we register none of those, so refuse
                // rather than leave the CLI waiting forever.
                try? write([
                    "type": "control_response",
                    "response": [
                        "subtype": "error",
                        "request_id": .string(id),
                        "error": .string("unsupported control request: \(request["subtype"]?.string ?? "?")"),
                    ],
                ])
            }

        case "control_cancel_request":
            sink.yield(.permissionCancelled(requestId: message["request_id"]?.string ?? ""))

        default:
            let event = ClaudeEvent(message: message)
            if case .sessionStarted(let info) = event { sessionId = info.sessionId }
            if case .conversationReset(let id, _) = event { sessionId = id }
            sink.yield(event)
        }
    }

    @discardableResult
    private func control(_ subtype: String, _ fields: [String: JSONValue] = [:]) async throws -> JSONValue {
        let id = UUID().uuidString
        var request = fields
        request["subtype"] = .string(subtype)
        let message: JSONValue = ["type": "control_request", "request_id": .string(id), "request": .object(request)]
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do {
                try write(message)
            } catch {
                pending[id] = nil
                continuation.resume(throwing: error)
            }
        }
    }

    private func write(_ message: JSONValue) throws {
        guard running, let io else { throw Failure.notRunning }
        try io.write(message)
    }
}
