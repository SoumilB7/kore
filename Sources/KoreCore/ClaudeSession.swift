import Foundation

public actor ClaudeSession {
    public enum PermissionMode: String, Sendable, CaseIterable {
        case `default`, acceptEdits, plan, auto, dontAsk, bypassPermissions
    }

    // claude refuses every bypass flag when run as root unless IS_SANDBOX is set.
    public static let bypassRefusedAsRoot = getuid() == 0 && ProcessInfo.processInfo.environment["IS_SANDBOX"] == nil

    public struct Options: Sendable {
        public var cwd: URL
        public var model: String?
        public var effort: String?
        public var permissionMode: PermissionMode
        public var fastMode: Bool?
        public var resume: String?
        var thinkingSummaries: Bool
        public var executable: URL?
        public var extraArgs: [String]
        public var environment: [String: String]
        public var pathFirst: String?
        public var switchModelsOnFlag: Bool?
        public var askHook: String?
        // Without --allow-dangerously-skip-permissions at launch, claude refuses set_permission_mode bypass.
        public var allowBypass = false
        var pinCompaction = true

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
                "--replay-user-messages",
                "--permission-prompt-tool", "stdio",
                "--permission-mode", permissionMode.rawValue,
            ]
            if permissionMode == .bypassPermissions || allowBypass { args.append("--allow-dangerously-skip-permissions") }
            if let model { args += ["--model", model] }
            if let effort { args += ["--effort", effort] }
            if let resume { args += ["--resume", resume] }
            var settings: [String] = []
            if let fastMode { settings.append(#""fastMode":\#(fastMode)"#) }
            if let switchModelsOnFlag { settings.append(#""switchModelsOnFlag":\#(switchModelsOnFlag)"#) }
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
    public private(set) var accountFile: URL?
    private var pending: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var running = false
    private var startOutput: String? = ""
    private var exitStatus: Int32?

    public private(set) var sessionId: String?
    public private(set) var capabilities: JSONValue = .null
    public private(set) var fastMode: ClaudeFastMode?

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

    public func send(_ text: String, uuid: String? = nil) throws {
        try send(content: .string(text), uuid: uuid)
    }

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

    public func interrupt(cancelQueued: Bool = false) async throws {
        try await control("interrupt", cancelQueued ? ["cancel_queued": true] : [:])
    }

    public func setPermissionMode(_ mode: PermissionMode) async throws {
        try await control("set_permission_mode", ["mode": .string(mode.rawValue)])
    }

    public func setModel(_ model: String?) async throws {
        try await control("set_model", ["model": model.map(JSONValue.string) ?? nil])
    }

    public func setEffort(_ level: String) async throws {
        try await control("apply_flag_settings", ["settings": ["effortLevel": .string(level)]])
    }

    public func setAutoCompact(_ on: Bool) async throws {
        try await control("apply_flag_settings", CompactionPin.claudeSwitch(on))
    }

    public func setAskHook(_ command: String?) async throws {
        let hooks: JSONValue = command.map { ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": .string($0)]]]]] } ?? .null
        try await control("apply_flag_settings", ["settings": ["hooks": hooks]])
    }

    public func setCrossSessionInbound(_ value: String?) async throws {
        try await control("apply_flag_settings", ["settings": ["crossSessionInbound": value.map(JSONValue.string) ?? .null]])
    }

    public func setFastMode(_ on: Bool) async throws {
        try await control("apply_flag_settings", Self.fastModeFields(on))
    }

    nonisolated static func fastModeFields(_ on: Bool) -> [String: JSONValue] {
        ["settings": ["fastMode": .bool(on)]]
    }

    public func generateTitle(from description: String) async throws -> String? {
        try await control("generate_session_title", ["description": .string(description), "persist": true])["title"]?
            .string
    }

    public func rename(_ title: String) async throws {
        try await control("rename_session", ["title": .string(title), "source": "host"])
    }

    public func stopTask(_ taskId: String) async throws {
        try await control("stop_task", ["task_id": .string(taskId)])
    }

    public nonisolated static func alreadyEnded(_ error: any Error) -> Bool {
        guard case Failure.controlError(let message) = error else { return false }
        return message.contains("is not running") || message.hasPrefix("No task found")
    }

    public func backgroundTask(toolUseId: String) async throws -> Bool {
        try await control("background_tasks", ["tool_use_id": .string(toolUseId)])["backgrounded"]?.bool ?? false
    }

    public func taskOutput(_ taskId: String) async throws -> String {
        try await control("get_task_output", ["task_id": .string(taskId)])["output"]?.string ?? ""
    }

    public func contextUsage() async throws -> JSONValue {
        try await control("get_context_usage", ["detail": "summary"])
    }

    public func listModels() async throws -> [JSONValue] {
        try await control("list_models")["models"]?.array ?? []
    }

    public func settings() async throws -> JSONValue {
        try await control("get_settings")
    }

    @discardableResult
    public func setRemoteControl(_ on: Bool, reattach: String? = nil) async throws -> JSONValue {
        try await control("remote_control", Self.remoteControl(on, reattach: reattach))
    }

    nonisolated static func remoteControl(_ on: Bool, reattach: String?) -> [String: JSONValue] {
        var fields: [String: JSONValue] = ["enabled": .bool(on)]
        if on, let reattach { fields["reattach_session_id"] = .string(reattach) }
        return fields
    }

    public func usage() async throws -> JSONValue {
        try await control("get_usage", ["skip_behaviors": true])
    }

    func authenticate(_ fields: [String: JSONValue]) async throws -> JSONValue {
        try await control("claude_authenticate", fields)
    }

    public func submitSignIn(_ code: LoginCallback.Code) async throws {
        _ = try await control("claude_oauth_callback", ["authorizationCode": .string(code.authorizationCode), "state": .string(code.state)])
    }

    func waitForSignIn() async throws -> JSONValue {
        try await control("claude_oauth_wait_for_completion")
    }

    public func close() {
        closeAsked = true
        guard running else { return }
        io?.close()
    }

    public func close(awaitingExit limit: Duration) async {
        close()
        guard let io else { return }
        let until = ContinuousClock.now + limit
        while io.isRunning, ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(20)) }
    }

    public func close(waiting limit: Duration) async -> Bool {
        io?.prepareOwnedClose()
        close()
        guard let io else { return true }
        return await io.waitForExit(within: limit)
    }

    private var pendingShutdown: PendingCLIShutdown? { io.map(PendingCLIShutdown.init) }

    public var processId: Int32? { io?.pid }
    public var processEnd: ProcessEnd? { io?.end }
    public private(set) var closeAsked = false

    static func accountFile(_ environment: [String: String]) -> URL {
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir).appendingPathComponent(".claude.json")
        }
        let home = environment["HOME"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".claude.json")
    }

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

    private static let deltaLine = Data(#"{"type":"stream_event","event":{"type":"content_block_delta","#.utf8)
    private static let quietDeltas = ["\"delta\":{\"type\":\"input_json_delta\"", "\"delta\":{\"type\":\"signature_delta\""]
        .map { Data($0.utf8) }
    nonisolated static func isQuietDelta(_ line: Data) -> Bool {
        line.starts(with: deltaLine) && quietDeltas.contains { line.range(of: $0) != nil }
    }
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
                // Refuse control requests we registered no handler for; otherwise the CLI waits forever.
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
