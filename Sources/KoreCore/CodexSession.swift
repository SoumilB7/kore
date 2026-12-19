import Foundation

// A turn/start sent while a turn runs steers that turn instead of starting a new one.
public actor CodexSession {
    public enum Permissions: String, Sendable, CaseIterable {
        case readOnly
        case askForApproval
        case approveForMe
        case fullAccess

        var approvalPolicy: JSONValue { self == .fullAccess ? "never" : "on-request" }

        var approvalsReviewer: JSONValue { self == .approveForMe ? "auto_review" : "user" }

        // Codex's thread/start takes a sandbox mode string; turn/start takes a sandbox policy object.
        var sandboxMode: JSONValue {
            switch self {
            case .readOnly: "read-only"
            case .askForApproval, .approveForMe: "workspace-write"
            case .fullAccess: "danger-full-access"
            }
        }

        var sandboxPolicy: JSONValue {
            switch self {
            case .readOnly: ["type": "readOnly"]
            case .askForApproval, .approveForMe: ["type": "workspaceWrite"]
            case .fullAccess: ["type": "dangerFullAccess"]
            }
        }
    }

    public struct Options: Sendable {
        public var cwd: URL
        public var model: String?
        public var effort: String?
        public var permissions: Permissions
        public var plan: Bool
        public var resume: String?
        public var forkAt: String?
        public var developerInstructions: String?
        public var executable: URL?
        public var environment: [String: String]
        public var serverArguments: [String] = []
        public var pathFirst: String?
        public var untrusted = false
        var pinCompaction = true
        public var compactWindow: Int?

        public func thread(_ params: [String: JSONValue]) -> JSONValue {
            var params = params
            var config = untrusted ? CodexSession.untrustedProjects(cwd).object ?? [:] : [:]
            if pinCompaction { config.merge(CompactionPin.codexConfig(window: compactWindow)) { $1 } }
            if !config.isEmpty { params["config"] = .object(config) }
            return .object(params)
        }

        public init(
            cwd: URL,
            model: String? = nil,
            effort: String? = nil,
            permissions: Permissions = .askForApproval,
            plan: Bool = false,
            resume: String? = nil,
            forkAt: String? = nil,
            developerInstructions: String? = nil,
            executable: URL? = nil,
            environment: [String: String] = [:]
        ) {
            self.cwd = cwd
            self.model = model
            self.effort = effort
            self.permissions = permissions
            self.plan = plan
            self.resume = resume
            self.forkAt = forkAt
            self.developerInstructions = developerInstructions
            self.executable = executable
            self.environment = environment
        }
    }

    public nonisolated let events: AsyncStream<CodexEvent>
    private let sink: AsyncStream<CodexEvent>.Continuation
    private let server: CodexAppServer
    private let options: Options
    private var permissions: Permissions
    private var plan: Bool
    private var effort: String?
    public var reasoningEffort: String? { effort }

    public private(set) var threadId = ""
    public private(set) var activeTurnId: String?
    private var finishedTurnId: String?
    public private(set) var model: String?
    public private(set) var threadModel: String?
    public private(set) var serviceTier: String?
    private var unloading: CheckedContinuation<Void, Never>?
    private var unloaded = false
    public private(set) var rolloutPath: String?
    public private(set) var startedFresh = false

    // Codex writes a thread's rollout with its first turn; before that it can't be resumed or compacted.
    var hasRollout: Bool { Self.rolloutExists(rolloutPath) }

    public nonisolated static func rolloutExists(_ path: String?) -> Bool {
        guard let path else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    nonisolated static func rolloutOnDisk(_ id: String, home: URL) -> Bool {
        let files = FileManager.default
        let suffix = "-\(id).jsonl"
        let archived = home.appendingPathComponent("archived_sessions")
        if let names = try? files.contentsOfDirectory(atPath: archived.path), names.contains(where: { $0.hasSuffix(suffix) }) { return true }
        let sessions = home.appendingPathComponent("sessions")
        func entries(_ url: URL) -> [URL] {
            ((try? files.contentsOfDirectory(atPath: url.path)) ?? []).map { url.appendingPathComponent($0) }
        }
        for year in entries(sessions) {
            for month in entries(year) {
                for day in entries(month) where ((try? files.contentsOfDirectory(atPath: day.path)) ?? []).contains(where: { $0.hasSuffix(suffix) }) {
                    return true
                }
            }
        }
        return false
    }

    public nonisolated static func isMissingRollout(_ error: any Error) -> Bool {
        guard case CodexAppServer.Failure.rpc(_, let message) = error else { return false }
        return message.localizedCaseInsensitiveContains("no rollout found")
    }
    public static func start(_ options: Options) async throws -> CodexSession {
        let session = try await launch(options)
        do {
            _ = try await session.open()
        } catch {
            await session.close()
            throw error
        }
        return session
    }

    public static func launch(_ options: Options) async throws -> CodexSession {
        let server = try await CodexAppServer.start(
            cwd: options.cwd, executable: options.executable, arguments: options.serverArguments, environment: options.environment,
            pathFirst: options.pathFirst)
        return CodexSession(server: server, options: options)
    }

    public func open(page limit: Int? = nil) async throws -> (turns: [JSONValue], earlier: String?)? {
        try await openThread(page: limit)
    }

    private init(server: CodexAppServer, options: Options) {
        self.server = server
        self.options = options
        (events, sink) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        permissions = options.permissions
        plan = options.plan
        effort = options.effort
    }

    public func send(_ text: String) async throws {
        try await send(input: [["type": "text", "text": .string(text), "text_elements": []]])
    }

    @discardableResult
    public func steer(input: JSONValue, clientId: String) async throws -> String {
        guard let turnId = activeTurnId else { throw CodexAppServer.Failure.rpc(code: -32600, message: "no active turn to steer") }
        let accepted = try await server.request(
            "turn/steer",
            ["threadId": .string(threadId), "expectedTurnId": .string(turnId), "input": input, "clientUserMessageId": .string(clientId)])
        return accepted["turnId"]?.string ?? turnId
    }

    public func approveDenied(_ event: JSONValue) async throws {
        _ = try await server.request("thread/approveGuardianDeniedAction", ["threadId": .string(threadId), "event": event])
    }

    @discardableResult
    public func send(input: JSONValue, clientId: String? = nil) async throws -> String? {
        var params: [String: JSONValue] = [
            "threadId": .string(threadId),
            "input": input,
            "approvalPolicy": permissions.approvalPolicy,
            "approvalsReviewer": permissions.approvalsReviewer,
            "sandboxPolicy": permissions.sandboxPolicy,
            "summary": "detailed",
        ]
        if let clientId { params["clientUserMessageId"] = .string(clientId) }
        if let effort { params["effort"] = .string(effort) }
        if let model {
            params["model"] = .string(model)
            var settings: [String: JSONValue] = ["model": .string(model)]
            if let effort { settings["reasoning_effort"] = .string(effort) }
            params["collaborationMode"] = ["mode": plan ? "plan" : "default", "settings": .object(settings)]
        }
        let started = try await server.request("turn/start", .object(params))
        let id = started["turn"]?["id"]?.string
        if let id, id != finishedTurnId { activeTurnId = id }
        return id
    }

    public func respond(to approval: CodexApproval, _ decision: CodexDecision) async throws {
        try await server.respond(to: approval.id, result: decision.result(for: approval))
    }

    public func interrupt() async throws {
        guard let turnId = activeTurnId else { return }
        _ = try await server.request("turn/interrupt", ["threadId": .string(threadId), "turnId": .string(turnId)])
    }

    public func readThread(_ id: String) async throws -> [JSONValue] {
        let result = try await server.request("thread/read", ["threadId": .string(id), "includeTurns": true])
        return result["thread"]?["turns"]?.array ?? []
    }

    public enum TurnsView: String, Sendable {
        case full
        case summary
        case notLoaded
    }

    public func revert(_ thread: String, before turn: String) async throws {
        let result = try await server.request(
            "thread/revert", .object(["threadId": .string(thread), "beforeTurnId": .string(turn)]))
        if let path = result["thread"]?["path"]?.string { rolloutPath = path }
    }

    public func turns(
        of thread: String? = nil, before cursor: String? = nil, limit: Int, view: TurnsView = .full
    ) async throws -> (turns: [JSONValue], earlier: String?) {
        let result = try await server.request("thread/turns/list", Self.turnsParams(thread ?? threadId, cursor, limit, view))
        return Self.page(result)
    }

    private static func turnsParams(_ thread: String, _ cursor: String?, _ limit: Int, _ view: TurnsView) -> JSONValue {
        var params: [String: JSONValue] = [
            "threadId": .string(thread), "sortDirection": "desc", "limit": .number(Double(limit)), "itemsView": .string(view.rawValue),
        ]
        if let cursor { params["cursor"] = .string(cursor) }
        return .object(params)
    }

    private static func page(_ result: JSONValue) -> (turns: [JSONValue], earlier: String?) {
        ((result["data"]?.array ?? []).reversed(), result["nextCursor"]?.string)
    }

    func threadInfo(_ id: String) async throws -> JSONValue {
        try await server.request("thread/read", ["threadId": .string(id), "includeTurns": false])["thread"] ?? .null
    }

    public func interrupt(thread: String, turn: String) async throws {
        _ = try await server.request("turn/interrupt", ["threadId": .string(thread), "turnId": .string(turn)])
    }

    public func backgroundTerminals(of thread: String? = nil) async throws -> [JSONValue] {
        let result = try await server.request("thread/backgroundTerminals/list", ["threadId": .string(thread ?? threadId)])
        guard let list = result["data"]?.array else { throw CodexAppServer.Failure.rpc(code: 0, message: "Codex sent no terminal list.") }
        return list
    }

    public func terminate(process: String, in thread: String? = nil) async throws -> Bool {
        let result = try await server.request(
            "thread/backgroundTerminals/terminate", ["threadId": .string(thread ?? threadId), "processId": .string(process)])
        guard let terminated = result["terminated"]?.bool else { throw CodexAppServer.Failure.rpc(code: 0, message: "Codex didn't say whether it stopped.") }
        return terminated
    }

    public func setPermissions(_ permissions: Permissions) {
        self.permissions = permissions
    }

    public func setPlanMode(_ on: Bool) {
        plan = on
    }

    public func setModel(_ model: String) {
        self.model = model
    }

    public func setEffort(_ effort: String?) {
        self.effort = effort
    }

    public func setServiceTier(_ tier: String?) async throws {
        _ = try await server.request("thread/settings/update", Self.serviceTierParams(threadId, tier))
        serviceTier = tier
    }

    static func serviceTierParams(_ thread: String, _ tier: String?) -> JSONValue {
        ["threadId": .string(thread), "serviceTier": tier.map(JSONValue.string) ?? .null]
    }

    public nonisolated static func fastTier(_ model: JSONValue) -> String? {
        let tiers = model["serviceTiers"]?.array ?? []
        let fast = tiers.first { $0["name"]?.string?.lowercased() == "fast" } ?? tiers.first { $0["id"]?.string == "priority" }
        return fast?["id"]?.string
    }

    public func models() async throws -> [JSONValue] {
        try await server.request("model/list")["data"]?.array ?? []
    }

    public func skills() async throws -> [JSONValue] {
        let data = try await server.request("skills/list", ["cwds": [.string(options.cwd.path)]])["data"]?.array ?? []
        let entry = data.first { $0["cwd"]?.string == options.cwd.path }
        return entry?["skills"]?.array ?? data.flatMap { $0["skills"]?.array ?? [] }
    }

    public func accountEmail() async -> String? {
        try? await server.request("account/read")["account"]?["email"]?.string
    }

    public func rateLimitsSnapshot(account: String?) async -> PlanSnapshot? {
        guard let limits = try? await server.request("account/rateLimits/read") else { return nil }
        return PlanSnapshot.codex(rateLimits: limits, account: account, source: "read")
    }

    public func planUsage() async throws -> PlanReading {
        try await PlanUsage.codex(server)
    }

    public func useReset(credit: String?, attempt: UUID) async throws -> PlanResetOutcome {
        try await PlanUsage.useReset(server, credit: credit, attempt: attempt)
    }

    @discardableResult
    public func setRemoteControl(_ on: Bool) async throws -> JSONValue {
        let request = Self.remoteControl(on)
        return try await server.request(request.method, request.params)
    }

    nonisolated static func remoteControl(_ on: Bool) -> (method: String, params: JSONValue) {
        (on ? "remoteControl/enable" : "remoteControl/disable", ["ephemeral": true])
    }

    public func remoteControlPairing() async throws -> JSONValue {
        try await server.request("remoteControl/pairing/start", ["manualCode": true])
    }

    public func compact() async throws {
        let empty = activeTurnId == nil && !hasRollout
        if empty, rolloutPath != nil {
            throw CodexAppServer.Failure.rpc(code: -32600, message: "Nothing to compact yet")
        }
        if let model, model != threadModel, activeTurnId == nil {
            if empty { throw CodexAppServer.Failure.rpc(code: -32600, message: "Nothing to compact yet") }
            try await reopen(model: model)
        }
        _ = try await server.request("thread/compact/start", ["threadId": .string(threadId)])
    }

    // Codex can't change an idle thread's model and ignores resume overrides while loaded: unsubscribe first.
    private func reopen(model: String) async throws {
        unloaded = false
        let status = try await server.request("thread/unsubscribe", ["threadId": .string(threadId)])["status"]?.string
        if status == "unsubscribed", !unloaded {
            let timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                await self?.didUnload()
            }
            await withCheckedContinuation { unloading = $0 }
            timeout.cancel()
        }
        let result = try await server.request("thread/resume", Self.reopenParams(threadId, model: model, options, permissions))
        threadModel = result["model"]?.string
        let wantedTier = serviceTier
        serviceTier = result["serviceTier"]?.string
        if serviceTier != wantedTier { try await setServiceTier(wantedTier) }
        guard threadModel == model else {
            throw CodexAppServer.Failure.rpc(
                code: -32600, message: "Codex kept this thread on \(threadModel ?? "its model"); send a message to move it to \(model)")
        }
    }

    static func reopenParams(_ thread: String, model: String, _ options: Options, _ permissions: Permissions) -> JSONValue {
        options.thread([
            "threadId": .string(thread), "model": .string(model), "cwd": .string(options.cwd.path), "excludeTurns": true,
            "approvalPolicy": permissions.approvalPolicy, "approvalsReviewer": permissions.approvalsReviewer,
            "sandbox": permissions.sandboxMode,
        ])
    }

    private func didUnload() {
        unloaded = true
        unloading?.resume()
        unloading = nil
    }

    public func rename(_ name: String) async throws {
        _ = try await server.request("thread/name/set", ["threadId": .string(threadId), "name": .string(name)])
    }

    public func inject(_ items: [JSONValue]) async throws {
        _ = try await server.request("thread/inject_items", ["threadId": .string(threadId), "items": .array(items)])
    }

    public func generateTitle(from text: String, model: String) async -> String? {
        let options = options
        let prompt = "Write a title of at most six words for a chat that begins with the message below. "
            + "Reply with the title only: no quotes, no full stop.\n\n" + String(text.prefix(2000))
        return await withTaskGroup(of: String?.self) { group in
            group.addTask {
                guard let server = try? await CodexAppServer.start(cwd: options.cwd, executable: options.executable, environment: options.environment)
                else { return nil }
                defer { Task { await server.close() } }
                guard let started = try? await server.request("thread/start", options.thread([
                    "cwd": .string(options.cwd.path), "model": .string(model), "ephemeral": true, "sandbox": "read-only",
                    "approvalPolicy": "never",
                ])), let thread = started["thread"]?["id"]?.string,
                    (try? await server.request("turn/start", [
                        "threadId": .string(thread), "input": [["type": "text", "text": .string(prompt), "text_elements": []]],
                    ])) != nil
                else { return nil }
                for await incoming in server.incoming {
                    switch incoming {
                    case .notification("item/completed", let params) where params["item"]?["type"]?.string == "agentMessage":
                        return params["item"]?["text"]?.string.flatMap(Self.title)
                    case .notification("turn/completed", _), .exited: return nil
                    default: continue
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(30))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    public nonisolated static func title(_ said: String) -> String? {
        var line = said.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        line = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’`*#. ").union(.whitespaces))
        return line.isEmpty || line.count > 80 ? nil : line
    }

    public func setGoal(_ objective: String) async throws {
        _ = try await server.request("thread/goal/set", ["threadId": .string(threadId), "objective": .string(objective)])
    }

    public func goal() async throws -> JSONValue? {
        let result = try await server.request("thread/goal/get", ["threadId": .string(threadId)])
        guard let goal = result["goal"], goal["objective"]?.string != nil else { return nil }
        return goal
    }

    public func clearGoal() async throws -> Bool {
        let result = try await server.request("thread/goal/clear", ["threadId": .string(threadId), "origin": "user"])
        return result["cleared"]?.bool ?? false
    }

    @discardableResult
    public func review(_ target: JSONValue) async throws -> String? {
        let started = try await server.request("review/start", ["threadId": .string(threadId), "target": target, "delivery": "inline"])
        let id = started["turn"]?["id"]?.string
        if let id, id != finishedTurnId { activeTurnId = id }
        return id
    }

    public func close() async {
        await server.close()
    }

    public func close(waiting limit: Duration) async -> Bool {
        await server.close(waiting: limit)
    }

    public var process: (id: Int32?, end: ProcessEnd?, closeAsked: Bool) {
        get async { (await server.processId, await server.processEnd, await server.closeAsked) }
    }

    // Codex takes project trust from the folder or its repo root, so mark every ancestor untrusted; -c fails.
    public static func untrustedProjects(_ folder: URL) -> JSONValue {
        var path = folder.standardizedFileURL.path
        var projects: [String: JSONValue] = [:]
        while true {
            projects[path] = ["trust_level": "untrusted"]
            guard path != "/", !path.isEmpty else { break }
            path = (path as NSString).deletingLastPathComponent
        }
        return ["projects": .object(projects)]
    }

    private func openThread(page limit: Int?) async throws -> (turns: [JSONValue], earlier: String?)? {
        var params: [String: JSONValue] = [
            "cwd": .string(options.cwd.path),
            "approvalPolicy": options.permissions.approvalPolicy,
            "approvalsReviewer": options.permissions.approvalsReviewer,
            "sandbox": options.permissions.sandboxMode,
        ]
        if let model = options.model { params["model"] = .string(model) }
        if let instructions = options.developerInstructions { params["developerInstructions"] = .string(instructions) }

        let result: JSONValue
        var page: (turns: [JSONValue], earlier: String?)?
        if let resume = options.resume, options.forkAt == nil {
            params["threadId"] = .string(resume)
            params["excludeTurns"] = true
            do {
                if let limit {
                    let replies = await server.requests([
                        ("thread/resume", options.thread(params)), ("thread/turns/list", Self.turnsParams(resume, nil, limit, .full)),
                    ])
                    result = try replies[0].get()
                    page = (try? replies[1].get()).map(Self.page)
                    if page?.turns.isEmpty ?? true {
                        page = (try? await server.request("thread/turns/list", Self.turnsParams(resume, nil, limit, .full))).map(Self.page)
                    }
                } else {
                    result = try await server.request("thread/resume", options.thread(params))
                }
            } catch where Self.isMissingRollout(error) {
                // Codex's rollout search can be cut short on a busy Mac; never replace an existing rollout with a new thread.
                if let home = await server.home, Self.rolloutOnDisk(resume, home: home) {
                    var again: JSONValue?
                    var last: any Error = error
                    for _ in 0..<2 where again == nil {
                        do {
                            again = try await server.request("thread/resume", options.thread(params))
                        } catch {
                            last = error
                            guard Self.isMissingRollout(error) else { throw error }
                        }
                    }
                    guard let again else { throw last }
                    result = again
                    if let limit { page = (try? await server.request("thread/turns/list", Self.turnsParams(resume, nil, limit, .full))).map(Self.page) }
                } else {
                    params["threadId"] = nil
                    params["excludeTurns"] = nil
                    result = try await server.request("thread/start", options.thread(params))
                    page = nil
                    startedFresh = true
                }
            }
        } else if let resume = options.resume, let turn = options.forkAt {
            params["threadId"] = .string(resume)
            params["lastTurnId"] = .string(turn)
            params["excludeTurns"] = true
            result = try await server.request("thread/fork", options.thread(params))
        } else {
            result = try await server.request("thread/start", options.thread(params))
        }
        threadId = result["thread"]?["id"]?.string ?? ""
        rolloutPath = result["thread"]?["path"]?.string
        if let limit, page == nil, options.forkAt != nil {
            page = try? await turns(limit: limit)
        }
        model = result["model"]?.string
        threadModel = model
        if effort == nil { effort = result["reasoningEffort"]?.string }
        serviceTier = result["serviceTier"]?.string
        sink.yield(.threadStarted(threadId: threadId, model: result["model"]?.string, raw: result))

        Task {
            for await message in server.incoming { await handle(message) }
        }
        return page
    }

    private func handle(_ message: CodexAppServer.Incoming) async {
        switch message {
        case .notification(let method, let params):
            if let other = params["threadId"]?.string, !threadId.isEmpty, other != threadId {
                sink.yield(.subThread(threadId: other, method: method, params: params))
            } else {
                sink.yield(event(method: method, params: params))
            }
        case .request(let id, let method, let params):
            if let approval = CodexApproval(id: id, method: method, params: params) {
                sink.yield(.approvalRequest(approval))
            } else {
                // Refuse server requests we don't handle; otherwise Codex waits forever.
                try? await server.respondError(to: id, message: "Kore does not handle \(method)")
            }
        case .stderr(let text):
            sink.yield(.stderr(text))
        case .exited(let status):
            activeTurnId = nil
            sink.yield(.exited(status: status))
            sink.finish()
        }
    }

    private func event(method: String, params: JSONValue) -> CodexEvent {
        switch method {
        case "turn/started": activeTurnId = params["turn"]?["id"]?.string
        case "turn/completed":
            let completed = params["turn"]?["id"]?.string
            if let activeTurnId, completed != activeTurnId { return .raw(method: method, params: params) }
            activeTurnId = nil
            finishedTurnId = completed
        case "thread/settings/updated":
            if let model = params["threadSettings"]?["model"]?.string { threadModel = model }
            if let settings = params["threadSettings"] { serviceTier = settings["serviceTier"]?.string }
        case "thread/closed": didUnload()
        default: break
        }
        return CodexEvent(notification: method, params: params)
    }
}

extension CodexEvent {
    public init(notification method: String, params: JSONValue) {
        let itemId = params["itemId"]?.string ?? ""
        let delta = params["delta"]?.string ?? ""
        self =
            switch method {
            case "turn/started": .turnStarted(turnId: params["turn"]?["id"]?.string ?? "")
            case "turn/completed": .turnCompleted(CodexTurnResult(params))
            case "item/started": .itemStarted(CodexItem(params["item"] ?? .null))
            case "item/completed": .itemCompleted(CodexItem(params["item"] ?? .null))
            case "item/agentMessage/delta": .textDelta(itemId: itemId, delta)
            case "item/reasoning/summaryTextDelta": .reasoningDelta(itemId: itemId, delta)
            case "item/plan/delta": .planDelta(itemId: itemId, delta)
            case "item/commandExecution/outputDelta": .commandOutputDelta(itemId: itemId, delta)
            case "serverRequest/resolved": .approvalResolved(requestId: params["requestId"] ?? .null)
            case "remoteControl/status/changed":
                .remoteControl(
                    status: params["status"]?.string ?? "", serverName: params["serverName"]?.string,
                    environment: params["environmentId"]?.string)
            case "error":
                .error(
                    message: CodexError.readable(params["error"]?["message"]?.string ?? "unknown error"),
                    willRetry: params["willRetry"]?.bool ?? false)
            default: .raw(method: method, params: params)
            }
    }
}
