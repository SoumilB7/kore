import Foundation
import KoreCore

/// One conversation with a CLI, translated into `ChatEvent`s. Everything CLI-shaped stays
/// behind this: request objects, item ids, how a tool's input is worded, attachment encoding,
/// local slash commands, and relaunching after the process exits.
@MainActor
package protocol ChatBackend: AnyObject {
    var events: AsyncStream<ChatEvent> { get }
    /// Claude session id / Codex thread id, once known.
    var sessionId: String? { get }
    /// The chat on the other side (a box's) sends a card's follow-up itself (`followsUpThere`).
    var followsUpThere: Bool { get }
    /// Agents observed from another client's files, whose work this CLI does not own.
    var observedAgents: Set<String> { get }
    /// Each history it replaces is whole (a box's log, started again): nothing the chat took
    /// since its last replay is taken again after it, as it is after a CLI's corrected page.
    var historiesWhole: Bool { get }
    /// Explicit login switch: stop only this CLI's work and confirm its process ended.
    func relaunchAfterAccountChange() async -> Bool

    /// Launches the CLI; a resumed session's past arrives first, as one `.replayed`.
    /// Idempotent: callers can await it from anywhere.
    func start() async throws
    /// Text plus files. After `.exited`, relaunches and resumes the same session. Returns
    /// whether a turn is under way: false for commands the CLI runs without one (Codex's /plan
    /// toggle, /goal).
    /// `queued`: Kore's id for a message sent while a turn runs; `.queuedMessage(id:)` says where
    /// the CLI took it. nil for a normal send.
    /// `id`: the id the message's row carries (the same as `queued` for a queued one), by which
    /// `fork` and `rollback` find it: the CLI keeps it as the message's own (Claude's uuid), or
    /// the backend keeps what it stands for (Codex's turn).
    func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool
    /// A line of Kore's the next message carries to the agent, unseen in the transcript (Arsenal
    /// turned on, off or to another tier: `KoreReach.note`).
    func noteNextTurn(_ note: String)
    func interrupt() async
    func respond(to approvalID: String, _ decision: Decision) async
    /// The held-messages card answered (`ClaudePeerHolds`); `by`: the chat that let them in, when
    /// not the user. Elsewhere, the card's own answer.
    func answerHeld(allow: Bool, by: String?) async
    /// This chat's address as other sessions see it (`uds:/tmp/cc-socks/<pid>.sock`), when it has one.
    var peerAddress: String? { get }
    /// Before `start()`, sets what the CLI launches with.
    func setMode(_ id: String) async throws
    /// The owner moved the chat's ceiling (`ModeCeilings`); a box keeps its own chats'.
    func setModeCeiling(_ level: Int?)
    /// The freest mode it may carry on in without its owner, exactly (`BackendOptions.modeMost`).
    func setModeMost(_ id: String?)
    /// The chat became a helper of another chat's, or the owner took it over (`BackendOptions.guardFiles`).
    func setFileGuard(_ on: Bool) async
    /// A no-op for providers without a plan toggle.
    func setPlanMode(_ on: Bool) async
    func setModel(_ id: String) async throws
    func setEffort(_ level: String) async
    /// Its `.fastModeChanged` follows. Throws the CLI's reason when it can't.
    func setFastMode(_ on: Bool) async throws
    func rename(_ title: String) async throws
    func stopAgent(_ id: String) async
    /// Stops a running command (`ActiveCommand`): Claude's `stop_task`, Codex's
    /// `backgroundTerminals/terminate`. Its `.commandEnded` follows; one the CLI says had already
    /// ended ends as done. Throws the CLI's reason when it can't.
    func stopCommand(_ id: String) async throws
    /// Sends a long foreground command to the background (Claude's `background_tasks`): the call
    /// that waits on it returns, the command runs on as the same row.
    func backgroundCommand(_ id: String) async throws
    /// The end of a command's output as the CLI reads it (Claude's `get_task_output`), for one
    /// whose output Kore can't read itself; nil when there's none.
    func commandOutput(_ id: String) async -> String?
    /// A pane showing commands opened (true) or closed: while one is open the CLI is asked about
    /// them more often (Codex's CPU and memory).
    func watchCommands(_ closely: Bool) async
    /// A sub-agent's own messages and tool calls, tagged with its `AgentID`, for its card: the
    /// whole history each time. Needed for agents of a past session and for Codex children
    /// opened later; a live foreground agent's events arrive as it runs, and a Claude
    /// background agent's are tailed from its transcript while it runs.
    func agentHistory(_ id: String) async -> [ChatEvent]
    /// Where a fork from a user message starts: the history before that message, in a new
    /// session. `id` is the message's id (`.userMessage`'s); without one, or one the history
    /// doesn't hold, it's found by its text, where only one message has it.
    func fork(message id: String?, text: String) async throws -> ForkStart
    /// A fork of the whole conversation so far, in a new session (forking from the last answer;
    /// an earlier answer forks before the next user message instead).
    func forkAtEnd() async throws -> ForkStart
    /// Takes this session back to before a user (or peer) message, in place: the message and
    /// everything after it leave the CLI's history (`id` and `text` as for `fork`). Gives back the
    /// history left, and whether more comes before it. Files aren't touched. A CLI still starting
    /// starts first, so it comes up cut too.
    func rollback(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool)
    /// After a rollback: what putting back the files its cut turns changed would do now, as they
    /// were before the cut message (`FileHistory`); nil when there's nothing kept to.
    func restorePlan() async -> FileRestorePlan?
    /// Puts them back: what it replaces or removes goes to the Trash; a file changed since, or
    /// outside the folder, stays and is listed. Nil when there was nothing to.
    func restoreFiles() async -> FileRestorePlan?
    /// The page of conversation before what's shown (before a compaction), oldest first, and
    /// whether more comes before it; nil when there's none.
    func earlier() async -> (events: [ChatEvent], more: Bool)?
    /// As `earlier`, as far back as `turns` user turns: the message scroller's jump.
    func earlier(turns: Int) async -> (events: [ChatEvent], more: Bool)?
    /// The user's messages before what's shown, oldest first, without loading the conversation
    /// around them: the message scroller's dim marks.
    func earlierMessages() async -> [EarlierMessage]
    /// `turns` user turns of the conversation before `cursor` (nil: before what the chat holds,
    /// where `earlier()` reads next), read without moving where `earlier()` reads: find's search
    /// of what isn't loaded, and the stretch of it find loads. Nil when there's none.
    func history(before cursor: String?, turns: Int) async -> HistoryPage?
    /// Where earlier history would go on from if this message were the first one held, and the
    /// messages before there; nil when the history can't give back what's before it (not written
    /// yet, no CLI to ask), and the chat keeps it. Nothing changes until `unloaded(to:)`.
    func unloadPoint(message id: String?, text: String) async -> UnloadPoint?
    /// What's before that message is read as earlier conversation from now on.
    func unloaded(to earlier: String)
    /// Summarizes the conversation to free context (Claude `/compact`, Codex
    /// `thread/compact/start`): `.compactionStarted`, then `.compacted` or `.compactionFailed`.
    /// `instructions` say what the summary should keep, where the CLI takes them (Claude).
    func compact(instructions: String) async throws
    /// The account and its plan's limits (the usage popup): read through the chat's CLI while it
    /// runs, else through a short-lived one. Nothing goes into the conversation.
    func usage() async throws -> PlanReading
    /// Kore's share of each limit in `reading`, from this Mac's files (`KoreUsage`); nil for a
    /// backend with no plan.
    func koreShares(for reading: PlanReading) async -> KoreShares?
    /// Uses one of the account's full resets of its limits (`credit`, or the CLI's pick), as
    /// the attempt `attempt`: irreversible, so only on the user's confirmed ask.
    func useReset(credit: String?, attempt: UUID) async throws -> PlanResetOutcome
    /// Turns the CLI's own remote control of this chat on or off (starting the CLI if need be);
    /// its `.remoteControl` states follow. It stays on across a relaunch as the same login.
    /// Throws the CLI's reason when it can't.
    func setRemoteControl(_ on: Bool) async throws
    /// The account is changing: remote control belongs to the login that turned it on, so it
    /// ends here and the chat comes back as the new login without it.
    func endRemoteForAccountChange()
    /// Ends the CLI's process, quietly, so the next `start()` launches it again and resumes the
    /// same session: after the account changed, it runs as the new one; after a turn stalled or
    /// ignored a Stop, it's a fresh process. `reason` is logged.
    func relaunch(reason: String) async
    /// Ends an idle CLI's process, quietly, as `relaunch` does, for its chat's rest: the next
    /// `start()` (a send, a key in the composer) resumes the same session, the transcript kept.
    /// False when it can't rest: no process of its own (a box's chat rests on its box), none
    /// running, or one that has to stay up (remote control).
    func rest() async -> Bool
    /// The CLI's model list, read again from the running CLI; nil when it isn't running or can't.
    func listModels() async -> [ModelOption]?
    /// A row the chat showed of its own that the CLI isn't sent (a typed /compact): a backend whose
    /// history is kept elsewhere (a box's) keeps it there.
    func keepRow(_ text: String, id: String) async
    /// The chat's auto-compact point changed (nil: off): a backend that keeps the chat elsewhere
    /// (a box) keeps it there too.
    func keepAutoCompact(_ point: Int?)
    /// "Allow commands in Plan" lives where the chat runs (a box's chat): the switch is kept
    /// there, and the chat there answers each permission, never this one.
    var keepsPlanAllow: Bool { get }
    func keepPlanAllow(_ on: Bool)
    /// An agent's Always rule kept or taken back in its folder (`AgentRules`): Claude's hook
    /// follows it.
    func agentRulesChanged() async
    /// The chat's name goes to the CLI when the CLI starts with another (`ChatEvent.titleAnnounced`);
    /// a box's chat does it there.
    var tellsAnnouncedName: Bool { get }
    func close() async
}

/// What a backend is made with.
package struct BackendOptions {
    package let folder: URL
    /// A past session to show and continue.
    package var resume: SessionSummary?
    /// The provider's mode id to launch in.
    package var mode: String
    package var planMode = false
    /// The highest mode level it may launch in or carry on from its history in (`ModeCeilings`).
    package var modeCeiling: Int?
    /// The freest mode it may launch in or carry on from its history in, exactly: a chat another
    /// chat's agent opened is no freer than that chat (`ProviderDescriptor.held(_:under:most:)`).
    package var modeMost: String?
    /// A chat an Arsenal chat opened (until the owner takes it over): what deletes files asks the
    /// owner first, whatever the mode (`HelperFileGuard`).
    package var guardFiles = false
    /// Kore runs as root (a box's kore-host can): Claude refuses every bypass flag then, so its
    /// chats launch without one and Full access isn't offered (`ClaudeBackend.setMode`).
    package var bypassRefusedAsRoot = ClaudeSession.bypassRefusedAsRoot
    /// Launch on this model and effort instead of the CLI's defaults (a fork keeps the
    /// original's; the dev hook's cheap test models).
    package var model: String?
    package var effort: String?
    /// Fast mode as the user last set it in this chat; nil keeps the CLI's own (Claude's is off).
    package var fastMode: Bool?
    /// A fork the CLI makes when it starts (Codex) or on its first message (Claude), and the
    /// title it gets.
    package var fork: ForkPoint?
    package var forkTitle: String?
    /// An imported chat: rows Kore wrote into its history (shown from the source instead), and
    /// another agent's instruction file it gets at each launch.
    package var hiddenRows: Set<String> = []
    package var instructions: URL?
    /// The chat's pass for Kore's agent channel, in its CLI's environment (`AgentPasses`).
    package var agentPass: String?
    /// The MCP server that goes with the pass: nil for the Mac's own (`KoreReach.mac`); a box's
    /// chat gets kore-host's (`ChatServices.agentServer`).
    package var agentServer: KoreReach.Server?
    /// The variables naming its chat to Kore's resource guard (`GuardOwner.chatVariable`): every
    /// process the CLI starts inherits them, so the guard can end a runaway command and stop only
    /// that chat's turn.
    package var guardVariables: [String: String] = [:]
    /// Variables the CLI starts with, read at each start, so a relaunch takes a change
    /// (`Chat.launchEnvironment`).
    package var environment: (@MainActor () throws -> [String: String])?
    /// The folder is restricted (`FolderTrust`), read at each start, so a relaunch takes a change:
    /// Claude starts without the folder's project and local settings (`--setting-sources user`).
    package var restricted: (@MainActor () -> Bool)?
    /// Where the plan's windows a turn reports go besides the log (the app's usage mark).
    package var planWindows: (@MainActor @Sendable (PlanSnapshot?) -> Void)?
    /// Its CLI is up, whatever started it (a send, or a call that needs it: an earlier page, a
    /// fork, a rename): a resting chat is awake again.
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

/// How a fork begins.
package enum ForkStart: Sendable {
    /// The new tab's CLI makes the fork: launch with this.
    case pending(ForkPoint)
    /// The message was the first one: nothing comes before it, so a new chat.
    case fresh

    /// History comes before the fork's first message.
    package var filled: Bool { if case .pending = self { true } else { false } }
}

/// A session to fork, and the message its history runs through.
package struct ForkPoint: Sendable {
    package let from: String
    package let at: String
    /// That history, already read while finding the message (Claude), so the new tab shows it
    /// without reading the transcript again.
    package var history: ClaudeHistory.Page?
    /// The fork's own id, as Kore keeps it in the history (`KoreForks`) before its CLI lists it:
    /// Claude's new session takes it (`--session-id`). Nil for a fork Kore doesn't list itself.
    package var id: String?

    package init(from: String, at: String, history: ClaudeHistory.Page? = nil, id: String? = nil) {
        self.from = from
        self.at = at
        self.history = history
        self.id = id
    }
}

package enum ForkError: LocalizedError {
    case notFound
    /// Found only by its text, which more than one message has.
    case ambiguous
    /// The chat has nothing saved yet.
    case notSaved

    package var errorDescription: String? {
        switch self {
        case .notFound: "that message is no longer in the chat's saved history"
        case .ambiguous: "more than one message in the chat's saved history says the same, so it can't tell which one"
        case .notSaved: "the chat has nothing saved yet"
        }
    }
}

/// The files a turn changed. In a git work tree that's the diff between snapshots taken at
/// the turn's start and end, so shell edits (`sed` and the like) count too. Elsewhere it's what
/// the CLI reported: its own turn diff when it has one (Codex), else the turn's tool edits
/// merged per file. Two chats running in one folder at once see each other's edits in their
/// git diffs.
/// A user message that isn't loaded yet.
/// Where earlier history would go on from with a chat's oldest turns gone from memory
/// (`ChatBackend.unloadPoint`), and the messages before there.
package struct UnloadPoint: Sendable {
    package let earlier: String
    package let messages: [EarlierMessage]

    package init(earlier: String, messages: [EarlierMessage]) {
        self.earlier = earlier
        self.messages = messages
    }
}

/// A page of history read for find (`ChatBackend.history`): its events, oldest first, and the
/// cursor of what comes before it (nil: it starts the conversation).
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
    /// How many turns `earlier(turns:)` has to go back to bring it in.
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
    /// A card's follow-up (`Approval.retryMessage`) is sent by the chat on the other side (a
    /// box's chat answers the card itself and sends it): this side doesn't send it again.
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

    /// For a backend whose CLI has no Kore tools.
    package func noteNextTurn(_ note: String) {}

    /// For a backend without fast mode: it never reports one, so nothing offers it.
    package func setFastMode(_ on: Bool) async throws {}

    /// For a backend that can't compact.
    package func compact(instructions: String) async throws { throw CompactUnavailable() }

    /// For a backend that can't list its models again.
    package func listModels() async -> [ModelOption]? { nil }

    /// For a backend whose history is the CLI's own.
    package func keepRow(_ text: String, id: String) async {}

    /// For a backend whose chat's settings are this Mac's.
    package func keepAutoCompact(_ point: Int?) {}
    package func setModeCeiling(_ level: Int?) {}
    package func setModeMost(_ id: String?) {}
    package func setFileGuard(_ on: Bool) async {}

    package var keepsPlanAllow: Bool { false }
    package func agentRulesChanged() async {}
    package var tellsAnnouncedName: Bool { true }
    package func keepPlanAllow(_ on: Bool) {}

    /// For a backend with no account to read.
    package func usage() async throws -> PlanReading { throw UsageUnavailable() }

    /// For a backend with no plan.
    package func koreShares(for reading: PlanReading) async -> KoreShares? { nil }

    /// For a backend with no process of its own.
    package func relaunch(reason: String) async {}

    /// For a backend with no process of its own to rest.
    package func rest() async -> Bool { false }

    /// For a backend that runs no commands of its own.
    package func stopCommand(_ id: String) async throws { throw CommandUnavailable() }
    package func backgroundCommand(_ id: String) async throws { throw CommandUnavailable() }
    package func commandOutput(_ id: String) async -> String? { nil }
    package func watchCommands(_ closely: Bool) async {}

    /// For a backend whose CLI has no remote control.
    package func setRemoteControl(_ on: Bool) async throws { throw RemoteControlUnavailable() }
    package func endRemoteForAccountChange() {}

    /// For a backend whose CLI has no full resets.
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

/// Said once in the chat when an account switch ends its remote control.
package let remoteEndedForAccount = "Remote control is off: the account changed."

/// A reset asked of a chat with no CLI up: it isn't worth starting one, which could be on another login.
package struct ResetNeedsMessage: LocalizedError {
    package var errorDescription: String? { "send a message first, then use the reset" }
}

package struct UsageUnavailable: LocalizedError {
    package init() {}

    package var errorDescription: String? { "this chat has no account to read" }
}

/// Not tied to an actor, so a translator can replay history off the main thread; the lock
/// covers the backend and the translator touching it from different threads.
package final class TurnFiles: @unchecked Sendable {
    private let folder: URL
    private let lock = NSLock()
    private var snapshot: Task<GitSnapshot?, Never>?
    private var reported: [FileChange] = []
    private var turnDiff: String?
    /// For a restore after a rollback (`FileHistory`): each file as it was before the turn's first
    /// edit of it (nil: there was none), as the edit tools said; Codex's patch items, in order;
    /// the user message that started the turn.
    private var before: [String: Data?] = [:]
    private var patches: [JSONValue] = []
    private var message: String?
    private var nextMessage: String?

    package init(folder: URL) { self.folder = folder }

    /// Starts the turn's snapshot (git runs off the main actor). A turn already begun keeps its
    /// snapshot: Codex's begins at send, before its `turn/started`. True if this call began it.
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

    /// Waits for the start snapshot, so the CLI's first edit can't land before it.
    package func ready() async {
        let snapshot = lock.withLock { self.snapshot }
        _ = await snapshot?.value
    }

    package func record(_ changes: [FileChange]) { lock.withLock { reported += changes } }

    /// The user message (its uuid) that starts the turn begun, or the next one.
    package func mark(message id: String) {
        lock.withLock { if snapshot != nil { message = id } else { nextMessage = id } }
    }

    /// A file as an edit tool found it (Claude's `originalFile`; nil: it made the file). The
    /// turn's first word on a path wins.
    package func keep(_ path: String, before content: Data?) {
        lock.withLock { if before[path] == nil { before[path] = .some(content) } }
    }

    /// Codex's patch item (`fileChange`'s `changes`), applied already: turned back at the turn's
    /// end where there's no git snapshot.
    package func keepPatch(_ changes: JSONValue?) {
        guard let changes else { return }
        lock.withLock { patches.append(changes) }
    }

    /// The CLI's diff of the whole turn so far (replaces any earlier one). Kept as text: it
    /// grows with the turn and comes again after each edit, and git usually answers instead.
    package func setTurnDiff(_ diff: String) { lock.withLock { turnDiff = diff } }

    /// Drops a turn that never reached the CLI: nothing to diff, so no end snapshot.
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

    /// Ends the turn. The list is computed after (a git diff takes a moment); the next turn
    /// can begin meanwhile.
    /// `key` and `session`: where the turn is kept for a restore (`FileHistory`); none, not kept.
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
                // Kept before the turn's changes are said, off the main actor (file reads).
                let reported = reported
                await Task.detached(priority: .utility) {
                    let history = FileHistory.of(session)
                    history.append(Self.record(key: key, git: begin, changes: changes, reported: reported, kept: kept, in: history))
                }.value
            }
            return changes
        }
    }

    /// The session's cut, planned in `folder`; nil when none waits.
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

    /// The turn as a restore needs it: per file, how it was before (the start tree's in a repo, else
    /// a copy in `history`) and a hash of what it left. Blocking file IO.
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
        // Outside git (or a file git ignores): the tools' own "before", or Codex's patches turned back.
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

/// Wording shared by the backends.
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

    /// Small ids for blocks and turns the CLI doesn't name itself.
    package static func newID() -> String { UUID().uuidString }
}

/// Dev runs with `KORE_EVENT_LOG=<path>` append every event there, one per line, to check the
/// backends without a UI for each event.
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

    /// KORE_LOAD_AGENTS=1: loads every agent a replay names through `agentHistory`, logging its
    /// events under `history <id>` (checks sub-agent loading without a card to open).
    package static func loadAgents(_ event: ChatEvent, from backend: any ChatBackend) {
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

    /// KORE_EVENT_TIMES=1: each line starts with the time since the process started.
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
    /// Indented JSON, for showing a tool's whole input.
    package var pretty: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) }
    }
}
