import Foundation
import KoreCore

@MainActor
package protocol ChatBackend: AnyObject {
    var events: AsyncStream<ChatEvent> { get }
    var sessionId: String? { get }
    var followsUpThere: Bool { get }
    var observedAgents: Set<String> { get }
    var historiesWhole: Bool { get }
    func relaunchAfterAccountChange() async -> Bool

    func start() async throws
    func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool
    func noteNextTurn(_ note: String)
    func interrupt() async
    func respond(to approvalID: String, _ decision: Decision) async
    func answerHeld(allow: Bool, by: String?) async
    var peerAddress: String? { get }
    func setMode(_ id: String) async throws
    func setModeCeiling(_ level: Int?)
    func setModeMost(_ id: String?)
    func setFileGuard(_ on: Bool) async
    func setPlanMode(_ on: Bool) async
    func setModel(_ id: String) async throws
    func setEffort(_ level: String) async
    func setFastMode(_ on: Bool) async throws
    func rename(_ title: String) async throws
    func stopAgent(_ id: String) async
    func stopCommand(_ id: String) async throws
    func backgroundCommand(_ id: String) async throws
    func commandOutput(_ id: String) async -> String?
    func watchCommands(_ closely: Bool) async
    func agentHistory(_ id: String) async -> [ChatEvent]
    func fork(message id: String?, text: String) async throws -> ForkStart
    func forkAtEnd() async throws -> ForkStart
    func rollback(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool)
    func restorePlan() async -> FileRestorePlan?
    func restoreFiles() async -> FileRestorePlan?
    func earlier() async -> (events: [ChatEvent], more: Bool)?
    func earlier(turns: Int) async -> (events: [ChatEvent], more: Bool)?
    func earlierMessages() async -> [EarlierMessage]
    func history(before cursor: String?, turns: Int) async -> HistoryPage?
    func unloadPoint(message id: String?, text: String) async -> UnloadPoint?
    func unloaded(to earlier: String)
    func compact(instructions: String) async throws
    func usage() async throws -> PlanReading
    func koreShares(for reading: PlanReading) async -> KoreShares?
    func useReset(credit: String?, attempt: UUID) async throws -> PlanResetOutcome
    func setRemoteControl(_ on: Bool) async throws
    func endRemoteForAccountChange()
    func relaunch(reason: String) async
    func rest() async -> Bool
    func listModels() async -> [ModelOption]?
    func keepRow(_ text: String, id: String) async
    func keepAutoCompact(_ point: Int?)
    var keepsPlanAllow: Bool { get }
    func keepPlanAllow(_ on: Bool)
    func agentRulesChanged() async
    var tellsAnnouncedName: Bool { get }
    func close() async
}

package struct BackendOptions {
    package let folder: URL
    package var resume: SessionSummary?
    package var mode: String
    package var planMode = false
    package var modeCeiling: Int?
    package var modeMost: String?
    package var guardFiles = false
    // Claude refuses every bypass-permissions flag when running as root.
    package var bypassRefusedAsRoot = ClaudeSession.bypassRefusedAsRoot
    package var model: String?
    package var effort: String?
    package var fastMode: Bool?
    package var fork: ForkPoint?
    package var forkTitle: String?
    var hiddenRows: Set<String> = []
    package var instructions: URL?
    package var agentPass: String?
    package var agentServer: KoreReach.Server?
    var guardVariables: [String: String] = [:]
    package var environment: (@MainActor () throws -> [String: String])?
    package var restricted: (@MainActor () -> Bool)?
    package var planWindows: (@MainActor @Sendable (PlanSnapshot?) -> Void)?
    package var started: (@MainActor @Sendable () -> Void)?

    package init(
        folder: URL, resume: SessionSummary? = nil, mode: String, planMode: Bool = false, model: String? = nil,
        effort: String? = nil, fork: ForkPoint? = nil, forkTitle: String? = nil
    ) {
        self.folder = folder
        self.resume = resume
        self.mode = mode
        self.planMode = planMode
        self.model = model
        self.effort = effort
        self.fork = fork
        self.forkTitle = forkTitle
    }
}

package enum ForkStart: Sendable {
    case pending(ForkPoint)
    case fresh

    package var filled: Bool { if case .pending = self { true } else { false } }
}

package struct ForkPoint: Sendable {
    package let from: String
    package let at: String
    package var history: ClaudeHistory.Page?
    package var id: String?

    package init(from: String, at: String, history: ClaudeHistory.Page? = nil, id: String? = nil) {
        self.from = from
        self.at = at
        self.history = history
        self.id = id
    }
}

enum ForkError: LocalizedError {
    case notFound
    case ambiguous
    case notSaved

    package var errorDescription: String? {
        switch self {
        case .notFound: "that message is no longer in the chat's saved history"
        case .ambiguous: "more than one message in the chat's saved history says the same, so it can't tell which one"
        case .notSaved: "the chat has nothing saved yet"
        }
    }
}

package struct UnloadPoint: Sendable {
    package let earlier: String
    package let messages: [EarlierMessage]

    package init(earlier: String, messages: [EarlierMessage]) {
        self.earlier = earlier
        self.messages = messages
    }
}

package struct HistoryPage: Sendable {
    package let events: [ChatEvent]
    package let earlier: String?

    package init(events: [ChatEvent], earlier: String?) {
        self.events = events
        self.earlier = earlier
    }
}

package struct EarlierMessage: Equatable, Sendable, Codable {
    package let text: String
    package let turns: Int

    package init(text: String, turns: Int) {
        self.text = text
        self.turns = turns
    }
}

extension ChatBackend {
    package func answerHeld(allow: Bool, by: String?) async { await respond(to: "peer-hold", allow ? .allow : .deny) }
    package var peerAddress: String? { nil }
    package func earlier(turns: Int) async -> (events: [ChatEvent], more: Bool)? { await earlier() }
    package func earlierMessages() async -> [EarlierMessage] { [] }
    package func history(before cursor: String?, turns: Int) async -> HistoryPage? { nil }
    package func unloadPoint(message id: String?, text: String) async -> UnloadPoint? { nil }
    package func unloaded(to earlier: String) {}
    package func restorePlan() async -> FileRestorePlan? { nil }
    package func restoreFiles() async -> FileRestorePlan? { nil }
    package var followsUpThere: Bool { false }
    package var observedAgents: Set<String> { [] }
    package var historiesWhole: Bool { false }
    package func relaunchAfterAccountChange() async -> Bool {
        await relaunch(reason: "account changed")
        return true
    }

    package func send(_ text: String, files: [Attachments.File]) async throws -> Bool {
        try await send(text, files: files, queued: nil, id: nil)
    }

    package func send(_ text: String, files: [Attachments.File], queued: String?) async throws -> Bool {
        try await send(text, files: files, queued: queued, id: queued)
    }

    package func noteNextTurn(_ note: String) {}

    package func setFastMode(_ on: Bool) async throws {}

    package func compact(instructions: String) async throws { throw CompactUnavailable() }

    package func listModels() async -> [ModelOption]? { nil }

    package func keepRow(_ text: String, id: String) async {}

    package func keepAutoCompact(_ point: Int?) {}
    package func setModeCeiling(_ level: Int?) {}
    package func setModeMost(_ id: String?) {}
    package func setFileGuard(_ on: Bool) async {}

    package var keepsPlanAllow: Bool { false }
    package func agentRulesChanged() async {}
    package var tellsAnnouncedName: Bool { true }
    package func keepPlanAllow(_ on: Bool) {}

    package func usage() async throws -> PlanReading { throw UsageUnavailable() }

    package func koreShares(for reading: PlanReading) async -> KoreShares? { nil }

    package func relaunch(reason: String) async {}

    package func rest() async -> Bool { false }

    package func stopCommand(_ id: String) async throws { throw CommandUnavailable() }
    package func backgroundCommand(_ id: String) async throws { throw CommandUnavailable() }
    package func commandOutput(_ id: String) async -> String? { nil }
    package func watchCommands(_ closely: Bool) async {}

    package func setRemoteControl(_ on: Bool) async throws { throw RemoteControlUnavailable() }
    package func endRemoteForAccountChange() {}

    package func useReset(credit: String?, attempt: UUID) async throws -> PlanResetOutcome { throw UsageUnavailable() }
}

package struct CompactUnavailable: Error, CustomStringConvertible {
    package var description: String { "This chat can't be compacted" }
}

package struct CommandUnavailable: LocalizedError {
    package var errorDescription: String? { "this chat's CLI can't do that" }
}

package struct RemoteControlUnavailable: LocalizedError {
    package var errorDescription: String? { "this chat's CLI has no remote control" }
}

package let remoteEndedForAccount = "Remote control is off: the account changed."

package struct ResetNeedsMessage: LocalizedError {
    package var errorDescription: String? { "send a message first, then use the reset" }
}

package struct UsageUnavailable: LocalizedError {
    package init() {}

    package var errorDescription: String? { "this chat has no account to read" }
}

package final class TurnFiles: @unchecked Sendable {
    private let folder: URL
    private let lock = NSLock()
    private var snapshot: Task<GitSnapshot?, Never>?
    private var reported: [FileChange] = []
    private var turnDiff: String?
    private var before: [String: Data?] = [:]
    private var patches: [JSONValue] = []
    private var message: String?
    private var nextMessage: String?

    package init(folder: URL) { self.folder = folder }

    @discardableResult
    package func begin() -> Bool {
        lock.withLock {
            guard snapshot == nil else { return false }
            let folder = folder
            snapshot = Task.detached { await GitSnapshot.take(folder) }
            reported = []
            turnDiff = nil
            before = [:]
            patches = []
            message = nextMessage
            nextMessage = nil
            return true
        }
    }

    package func ready() async {
        let snapshot = lock.withLock { self.snapshot }
        _ = await snapshot?.value
    }

    package func record(_ changes: [FileChange]) { lock.withLock { reported += changes } }

    package func mark(message id: String) {
        lock.withLock { if snapshot != nil { message = id } else { nextMessage = id } }
    }

    package func keep(_ path: String, before content: Data?) {
        lock.withLock { if before[path] == nil { before[path] = .some(content) } }
    }

    func keepPatch(_ changes: JSONValue?) {
        guard let changes else { return }
        lock.withLock { patches.append(changes) }
    }

    func setTurnDiff(_ diff: String) { lock.withLock { turnDiff = diff } }

    package func discard() {
        lock.withLock {
            snapshot = nil
            reported = []
            turnDiff = nil
            before = [:]
            patches = []
            message = nil
        }
    }

    package func finish(key: String? = nil, session: String? = nil) -> Task<[FileChange], Never> {
        let folder = folder
        let (start, diff, reported, kept) = lock.withLock {
            let taken = (snapshot, turnDiff, FileChange.mergedByPath(self.reported), Kept(before: before, patches: patches, message: message))
            snapshot = nil
            self.reported = []
            turnDiff = nil
            before = [:]
            patches = []
            message = nil
            return taken
        }
        return Task {
            let begin = await start?.value
            let changes: [FileChange]
            if let begin, let end = await GitSnapshot.take(folder, after: begin) {
                changes = await begin.changes(to: end)
            } else if let diff {
                changes = UnifiedDiff.files(diff, root: folder)
            } else {
                changes = reported
            }
            if let key, let session {
                let reported = reported
                await Task.detached(priority: .utility) {
                    let history = FileHistory.of(session)
                    history.append(Self.record(key: key, git: begin, changes: changes, reported: reported, kept: kept, in: history))
                }.value
            }
            return changes
        }
    }

    package static func plan(session: String?, folder: URL) async -> FileRestorePlan? {
        guard let session, FileHistory.of(session).hasCut else { return nil }
        return await FileHistory.of(session).plan(in: folder)
    }

    package static func restore(session: String?, folder: URL) async -> FileRestorePlan? {
        guard let session, FileHistory.of(session).hasCut else { return nil }
        return await FileHistory.of(session).restore(in: folder)
    }

    struct Kept: Sendable {
        var before: [String: Data?]
        var patches: [JSONValue]
        var message: String?
    }

    static func record(key: String, git: GitSnapshot?, changes: [FileChange], reported: [FileChange], kept: Kept, in history: FileHistory)
        -> TurnFileRecord
    {
        var files: [TurnFileRecord.File] = []
        var seen: Set<String> = []
        func add(_ path: String, _ before: TurnFileRecord.Before) {
            let path = FileRestore.real(path)
            guard seen.insert(path).inserted else { return }
            files.append(.init(path: path, before: before, after: FileRestore.hash(path)))
        }
        func copy(_ data: Data) -> TurnFileRecord.Before { history.keep(data).map { .kept($0) } ?? .none }
        if let git {
            let root = git.root.path.hasSuffix("/") ? git.root.path : git.root.path + "/"
            func inRepo(_ path: String) -> String { path.hasPrefix(root) ? String(path.dropFirst(root.count)) : path }
            for change in changes {
                switch change.kind {
                case .add: add(change.path, .absent)
                case .update, .delete: add(change.path, .git(inRepo(change.path)))
                case .move(let from):
                    add(from, .git(inRepo(from)))
                    add(change.path, .absent)
                }
            }
        }
        let backwards = ReverseDiff.patches(kept.patches)
        var paths: [String] = []
        for change in reported {
            if case .move(let from) = change.kind { paths.append(from) }
            paths.append(change.path)
        }
        paths += kept.before.keys.sorted() + backwards.order
        for path in paths where !seen.contains(FileRestore.real(path)) {
            if let content = kept.before[path] {
                add(path, content.map(copy) ?? .absent)
            } else if let state = backwards.states[path] {
                switch state {
                case .absent: add(path, .absent)
                case .content(let data): add(path, copy(data))
                case .unknown: add(path, .none)
                }
            } else {
                add(path, .none)
            }
        }
        return TurnFileRecord(key: key, message: kept.message, at: .now, git: git.map { .init(root: $0.root.path, tree: $0.treeId) }, files: files)
    }
}

package enum ToolText {
    package static func relative(_ path: String, in folder: URL) -> String {
        let root = folder.path + "/"
        return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : path
    }

    package static func options(_ json: JSONValue?) -> [Approval.Option] {
        (json?.array ?? []).map {
            Approval.Option(
                label: $0["label"]?.string ?? "", description: $0["description"]?.string ?? "",
                preview: $0["preview"]?.string.flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    package static func newID() -> String { UUID().uuidString }
}

@MainActor
package enum EventLog {
    private static let handle: FileHandle? = {
        guard let path = ProcessInfo.processInfo.environment["KORE_EVENT_LOG"] else { return nil }
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }()

    package static func write(_ event: ChatEvent, prefix: String = "") {
        guard handle != nil else { return }
        if case .replayed(let events) = event {
            write(line: prefix + "replayed \(events.count)")
            for event in events { write(event, prefix: "  ") }
            return
        }
        var text = String(describing: event)
        if text.count > 400 { text = String(text.prefix(400)) + "…" }
        write(line: prefix + text)
    }

    static func loadAgents(_ event: ChatEvent, from backend: any ChatBackend) {
        guard handle != nil, ProcessInfo.processInfo.environment["KORE_LOAD_AGENTS"] == "1",
            case .replayed(let events) = event
        else { return }
        let agents = events.compactMap { if case .agentSpawned(let agent) = $0 { agent.id } else { nil } }
        Task { @MainActor in
            for id in agents {
                let history = await backend.agentHistory(id)
                write(line: "history \(id) \(history.count)")
                for event in history { write(event, prefix: "  ") }
            }
        }
    }

    private static func write(line: String) {
        let time = times.map { String(format: "+%.0fms ", (Date().timeIntervalSince1970 - $0) * 1000) } ?? ""
        handle?.write(Data((time + line.replacingOccurrences(of: "\n", with: "⏎") + "\n").utf8))
    }

    private static let times: TimeInterval? = {
        guard ProcessInfo.processInfo.environment["KORE_EVENT_TIMES"] == "1" else { return nil }
        #if canImport(Darwin)
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000
        #else
        return Date().timeIntervalSince1970
        #endif
    }()
}

extension JSONValue {
    package var pretty: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) }
    }
}
