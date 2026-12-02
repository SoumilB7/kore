import Foundation
import HostClient
import KoreCore
import KoreHost
import LinkProtocol
import Testing

@testable import src

/// The box's end in this process: a CLI stand-in that keeps each call and answers as the real
/// ones' events would.
@MainActor
final class BoxCLI: ChatBackend {
    let events: AsyncStream<ChatEvent>
    let sink: AsyncStream<ChatEvent>.Continuation
    var sessionId: String? { "s1" }
    var calls: [String] = []
    var files: [Attachments.File] = []
    static let models = [
        ModelOption(id: "small", name: "Small", resolved: "small", efforts: ["low", "high"]),
        ModelOption(id: "other", name: "Other", resolved: "other", efforts: ["low", "high"]),
    ]
    /// A resumed Claude session's CLI never says its id (Kore resumed it by that id).
    let saysSession: Bool
    init(saysSession: Bool = true) {
        self.saysSession = saysSession
        (events, sink) = AsyncStream.makeStream()
    }
    func start() async throws {
        guard !calls.contains("start") else { return }
        calls.append("start")
        if saysSession { sink.yield(.sessionIdentified("s1")) }
        sink.yield(.controlsLoaded(ChatControls(models: Self.models, model: "small", effort: "low", commands: [SlashCommand(name: "review", description: "", hint: "", kind: .command)])))
        sink.yield(.contextUsage(ContextUsage(used: 30_000, window: 200_000, autoCompacts: true, at: .now)))
    }
    /// A message sent while a turn runs waits in the CLI, unanswered (a real CLI's queue).
    var holdsQueued = false
    func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
        calls.append("send \(text) \(id ?? "-")")
        self.files += files
        if holdsQueued, queued != nil { return true }
        let turn = "t\(calls.count)"
        sink.yield(.turnStarted(turn, origin: .user, at: .now))
        // One model request, its copy streamed twice as the CLI does.
        let request = RequestUsage(id: "msg-\(turn)", at: .now, model: "small", input: 1000, output: 200)
        sink.yield(.requestUsage(request))
        sink.yield(.requestUsage(request))
        for piece in ["Hi", ": ", text] { sink.yield(.text("b-\(turn)", .answer, piece)) }
        sink.yield(.turnFinished(turn, .completed, duration: .seconds(1)))
        return true
    }
    func interrupt() async { calls.append("interrupt") }
    /// Each answer with its decision (`ap1 allowAlways`), and what a test's CLI does with one.
    var answers: [String] = []
    var answered: ((String, Decision) -> Void)?
    func respond(to approvalID: String, _ decision: Decision) async {
        calls.append("respond \(approvalID)")
        answers.append("\(approvalID) \(decision)")
        answered?(approvalID, decision)
    }
    func setMode(_ id: String) async throws { calls.append("mode \(id)") }
    func setPlanMode(_ on: Bool) async {}
    func setDeleteGuard(_ on: Bool) async { calls.append("guard \(on)") }
    func setModel(_ id: String) async throws { calls.append("model \(id)") }
    func setEffort(_ level: String) async { calls.append("effort \(level)") }
    func rename(_ title: String) async throws {}
    func stopAgent(_ id: String) async {}
    func agentHistory(_ id: String) async -> [ChatEvent] { [] }
    func fork(message id: String?, text: String) async throws -> ForkStart { .pending(ForkPoint(from: "s1", at: id ?? "")) }
    func forkAtEnd() async throws -> ForkStart { .fresh }
    func rollback(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) {
        calls.append("rollback \(id ?? "-")")
        return ([.userMessage(text: "first", attachments: [], id: "m1"), .text("b0", .answer, "Hi: first")], false)
    }
    func earlier() async -> (events: [ChatEvent], more: Bool)? { ([.userMessage(text: "older", attachments: [], id: "m0")], false) }
    func compact(instructions: String) async throws {
        calls.append("compact")
        sink.yield(.compactionStarted(auto: false))
        sink.yield(.compacted(at: .now, from: 30_000, auto: false))
        sink.yield(.contextUsage(ContextUsage(used: 4_000, window: 200_000, autoCompacts: true, at: .now)))
    }
    func close() async { sink.finish() }
}

/// The client's end of a socket to an in-process kore-host, the hello's proof filled in as
/// `kore-host attach` fills it.
final class DaemonTransport: HostTransport, @unchecked Sendable {
    let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let path: String
    private let grant: Grant
    private var socket: HostSocket?
    private var nonce: String?
    private var helloSent = false

    init(path: String, grant: Grant) {
        self.path = path
        self.grant = grant
        (events, continuation) = AsyncStream.makeStream()
    }

    func start() throws {
        try MainActor.assumeIsolated {
            let socket = try HostListener.connect(to: path)
            self.socket = socket
            socket.start(
                max: LinkFrame.outboundMax,
                frame: { [weak self] data in
                    if case .challenge(let n)? = try? LinkMessage.decode(data) { self?.nonce = n }
                    self?.continuation.yield(.frame(data))
                },
                ended: { [weak self] in self?.continuation.yield(.closed("gone")); self?.continuation.finish() })
        }
    }

    func send(_ payload: Data) {
        MainActor.assumeIsolated {
            guard !helloSent, case .hello(let proto, let client, _, let commands, _)? = try? LinkMessage.decode(payload) else {
                socket?.send(payload)
                return
            }
            helloSent = true
            let proof = LinkProof.proof(secret: Data(base64Encoded: grant.secret) ?? Data(), nonce: nonce ?? "")
            socket?.send(.hello(proto: proto, client: client, proof: proof, commands: commands, grant: grant.name))
        }
    }

    func close() {
        MainActor.assumeIsolated {
            socket?.close()
            continuation.yield(.closed(nil))
            continuation.finish()
        }
    }
}

/// A box chat through a kore-host in this process, over its socket: the Mac's own `Chat` on a
/// `LinkChatBackend`, the box's on the CLI stand-in.
@MainActor
final class BoxRig {
    let root = URL(fileURLWithPath: "/tmp/kbp-\(UUID().uuidString.prefix(6))")
    let host: HostDaemon
    let grant: Grant
    let folder: URL
    var made: [BoxCLI] = []
    /// The past sessions each CLI on the box lists for a folder (no real CLI is asked).
    var sessions: [String: [SessionSummary]] = [:]
    /// The box's CLIs resume their sessions silently (a real Claude CLI's resume).
    var silentResume = false
    /// Where the Mac's chats count the box's requests; nil keeps them out.
    var usage: KoreUsage?
    /// The box's latest CLI stand-in. Before the box has made one (it starts a chat's CLI only
    /// when it needs it), the test records it rather than crash: wait on `made` first.
    var cli: BoxCLI {
        guard let last = made.last else {
            Issue.record("The box hasn't started a CLI yet")
            return BoxCLI()
        }
        return last
    }

    init(control: GrantControl = .full) throws {
        folder = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let paths = HostPaths(environment: [
            "HOME": root.path, "XDG_STATE_HOME": root.appendingPathComponent("state").path,
            "XDG_RUNTIME_DIR": root.appendingPathComponent("run").path, "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
        ])
        try HostConfig(folders: [folder.path]).save(paths.config)
        host = HostDaemon.forTest(paths: paths)
        host.filesTrash = .mac(root.appendingPathComponent(".Trash").path)
        try host.start()
        grant = try GrantStore(paths.grants).allow("laptop", control: control, socket: paths.socket)
        host.pastSessions = { [weak self] provider, _ in await MainActor.run { self?.sessions[provider.id] } ?? [] }
        host.services.backend = { [unowned self] _, _ in
            let cli = BoxCLI(saysSession: !self.silentResume)
            self.made.append(cli)
            return cli
        }
    }

    func connection() -> HostConnection {
        let (path, grant) = (host.paths.socket.path, grant)
        return HostConnection(alias: "local", cache: HostCache(alias: "local", root: root.appendingPathComponent("cache"))) {
            DaemonTransport(path: path, grant: grant)
        }
    }

    /// This Mac's chat on the box's chat `id` (a new one when nil).
    func chat(_ connection: HostConnection, id: String?, provider: ProviderDescriptor = .claude) -> (Chat, () -> LinkChatBackend?) {
        let services = HostServices()
        weak var made: LinkChatBackend?
        weak var opened: Chat?
        let folder = folder.path
        services.backend = { provider, options in
            let backend = LinkChatBackend(connection: connection, provider: provider, folder: folder, chatId: id, model: options.model)
            backend.whoIs = { _, _ in "you@example.com" }
            if let usage = self.usage {
                backend.usage = { request in Task { await usage.forwarded(request) } }
                backend.login = { box, cli, email in Task { await usage.boxLogin(box: box, cli: cli, email: email) } }
                backend.shares = { reading, cli in await usage.shares(for: reading, cli: cli) }
            }
            // As a box window wires it (`BoxChatServices`): a helper's opener, said and taken.
            backend.opener = { opened?.opener }
            backend.onOpener = { opener in opened?.opener = opener }
            made = backend
            return backend
        }
        let chat = Chat(
            provider: provider, folder: self.folder, modeMemory: ModeMemory(defaults: nil), compactMemory: AutoCompactMemory(defaults: nil),
            services: services)
        opened = chat
        return (chat, { made })
    }

    func finish() {
        host.stop()
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
func rows(_ chat: Chat, _ kind: TranscriptLog.Entry.Kind) -> [String] {
    chat.transcriptView.entries.filter { $0.kind == kind }.map(\.text)
}

@Suite("box parity", .serialized)
@MainActor
struct BoxParityTests {
    @Test func aBoxChatDoesWhatALocalOneDoes() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let connection = rig.connection()
        connection.retain()
        #expect(await until { connection.isOnline })
        #expect(connection.streams)
        let (chat, backend) = rig.chat(connection, id: nil)
        await chat.startOnce()

        // The box's CLI starts as the tab shows; its model list, model and wheel reach this chat.
        #expect(await until { chat.controls.models.map(\.id) == ["small", "other"] })
        #expect(chat.controls.modelId == "small")
        #expect(await until { chat.context.usage?.used == 30_000 })
        #expect(chat.sessionId == "s1")

        // A message: its row once, its answer streamed whole.
        #expect(chat.sendFromLink("hello"))
        #expect(await until { rows(chat, .answer) == ["Hi: hello"] && !chat.isBusy })
        #expect(rows(chat, .user) == ["hello"])
        let message = try #require(chat.transcriptView.entries.first { $0.kind == .user })
        #expect(rig.cli.calls.contains("send hello \(message.source ?? "")"))

        // Model and effort go to the box's CLI.
        chat.setModel(BoxCLI.models[1])
        chat.setEffort("high")
        #expect(await until { rig.cli.calls.contains("model other") && rig.cli.calls.contains("effort high") })

        // Compaction: the wheel's click compacts there, and the wheel reads it here.
        chat.compact()
        #expect(await until { rig.cli.calls.contains("compact") && chat.context.usage?.used == 4_000 && !chat.context.compacting })

        // A slash command the box's CLI offers.
        #expect(chat.sendFromLink("/review now"))
        #expect(await until { rig.cli.calls.contains { $0.hasPrefix("send /review now") } })
        #expect(await until { !chat.isBusy })

        // An approval asked there is answered here.
        rig.cli.sink.yield(.approvalRequested(Approval(id: "ap1", title: "Run ls", detail: nil, body: nil, canAlwaysAllow: false, questions: [])))
        #expect(await until { chat.approvals.pending.first?.id == "ap1" })
        chat.answer(chat.approvals.pending[0], .allow)
        #expect(await until { rig.cli.calls.contains("respond ap1") })
        let boxChat = try #require(rig.host.chats.first?.chat)
        #expect(boxChat.approvals.pending.isEmpty)

        // Earlier history, through the box's backend.
        let page = await backend()?.earlier()
        #expect(page?.events.count == 1)

        // A file: uploaded, then the box's CLI gets it by its path there.
        let file = rig.root.appendingPathComponent("notes.txt")
        try Data("box notes\n".utf8).write(to: file)
        #expect(chat.sendFromLink("read it", files: [file]))
        #expect(await until { !rig.cli.files.isEmpty })
        let sent = try #require(rig.cli.files.first)
        #expect(sent.url.path.hasPrefix(rig.root.path + "/state") && sent.name == "notes.txt")
        #expect(try Data(contentsOf: sent.url) == Data("box notes\n".utf8))
        #expect(await until { !chat.isBusy })

        // Fork: where it starts comes from the box's backend.
        let start = await chat.forkStart(message)
        guard case .pending(let point)? = start else { Issue.record("no fork point"); return }
        #expect(point.from == "s1" && point.at == message.source)

        // Rollback: the box's history is cut, and this chat shows what's left.
        chat.rollBack(message)
        #expect(await until { rows(chat, .user) == ["first"] })
        #expect(rig.cli.calls.contains("rollback \(message.source ?? "")"))
        #expect(rows(boxChat, .user) == ["first"])

        chat.close()
        connection.release()
    }

    @Test func aReopenedChatCatchesUpBySeq() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let connection = rig.connection()
        connection.retain()
        #expect(await until(30) { connection.isOnline })
        let (chat, backend) = rig.chat(connection, id: nil)
        await chat.startOnce()
        #expect(chat.sendFromLink("one"))
        #expect(await until(30) { rows(chat, .answer) == ["Hi: one"] && !chat.isBusy })
        let chatId = try #require(backend()?.chatId)
        // The copy on disk has every row the box has said (no fixed wait for the writes to land).
        let said = rig.host.chat(chatId)?.stream.seq
        #expect(await until(30) {
            connection.cache.flush()
            return connection.cache.events(chat: chatId).items.last?.s == said
        })
        chat.close()
        connection.release()

        // Meanwhile another client sends on the box.
        let hc = try #require(rig.host.chat(chatId))
        let seq = hc.stream.seq
        _ = rig.host.apply(.send(chatId: chatId, text: "two"), id: "p1", control: .act) { _ in }
        #expect(await until(30) { hc.stream.seq > seq + 3 })

        // Kore again: the copy shows at once, then only what came since.
        let again = rig.connection()
        let (reopened, _) = rig.chat(again, id: chatId)
        await reopened.startOnce()
        #expect(await until(30) { rows(reopened, .answer) == ["Hi: one"] })
        again.retain()
        #expect(await until(30) { rows(reopened, .answer) == ["Hi: one", "Hi: two"] })
        #expect(rows(reopened, .user) == ["one", "two"])
        reopened.close()
        again.release()
    }

    /// A follow from 0 (a reopened chat, nothing held here) brings the chat's past: a turn its
    /// log leaves open is history unless the box says it runs, and only what comes live after
    /// the catch-up starts one. A turn the box does run stays running.
    @Test func aFollowFromZeroNeverLeavesATurnRunning() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        // Its log: a turn its CLI took along without an end (no CLI runs for it now).
        for event: ChatEvent in [
            .userMessage(text: "hi", attachments: [], id: "m1"), .turnStarted("t1", origin: .user, at: .now), .text("b1", .answer, "half"),
        ] { hc.stream.add(event, by: nil) }
        let connection = rig.connection()
        connection.retain()
        defer { connection.release() }
        #expect(await until { connection.isOnline })
        let (chat, _) = rig.chat(connection, id: hc.id)
        await chat.startOnce()
        #expect(await until { rows(chat, .answer) == ["half"] })
        #expect(await until { !chat.isBusy && !chat.status.isRunning })
        // Live after the catch-up: a turn starts and ends as the box says.
        hc.stream.add(.turnStarted("t2", origin: .user, at: .now), by: nil)
        #expect(await until { chat.isBusy })
        hc.stream.add(.turnFinished("t2", .completed, duration: nil), by: nil)
        #expect(await until { !chat.isBusy })
        chat.close()

        // A turn the box's CLI is running now: a follow from 0 keeps it running.
        let running = try #require(rig.host.live(hc))
        await running.startOnce()
        #expect(await until { !rig.made.isEmpty })
        rig.cli.sink.yield(.turnStarted("t3", origin: .user, at: .now))
        #expect(await until { hc.running })
        let other = rig.connection()
        other.retain()
        defer { other.release() }
        #expect(await until { other.isOnline && other.chats[hc.id]?.running == true })
        let (watching, _) = rig.chat(other, id: hc.id)
        await watching.startOnce()
        rig.cli.sink.yield(.text("b3", .answer, "working"))
        #expect(await until { rows(watching, .answer).last == "working" })
        #expect(watching.isBusy)
        rig.cli.sink.yield(.turnFinished("t3", .completed, duration: nil))
        #expect(await until { !watching.isBusy })
        watching.close()
    }

    /// A long box chat closed and opened again (from History): its past comes as one history,
    /// rendered once, never played as live turns (no running state, no Stop, nothing for the
    /// title row to step through), and the composer works at once. A reopen keeps this Mac's
    /// copy, so only what's new is caught up.
    @Test func aLongChatClosedAndReopenedIsOneHistory() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let turns = 1000
        for i in 0..<turns {
            for event: ChatEvent in [
                .userMessage(text: "q\(i)", attachments: [], id: "m\(i)"), .turnStarted("t\(i)", origin: .user, at: .now),
                .text("b\(i)", .answer, "a\(i)"), .turnFinished("t\(i)", .completed, duration: nil),
            ] { hc.stream.add(event, by: nil) }
        }
        #expect(hc.stream.seq >= 4 * turns)
        let connection = rig.connection()
        connection.retain()
        defer { connection.release() }
        #expect(await until { connection.isOnline && connection.marksLive })

        /// A Mac chat on it: what its backend gave it, and whether it was ever busy after an event.
        func open() async -> (Chat, () -> [ChatEvent], () -> Bool) {
            let (chat, _) = rig.chat(connection, id: hc.id)
            var raw: [ChatEvent] = []
            var everBusy = false
            chat.backendTap = { raw.append($0) }
            (chat.services as? HostServices)?.onEvent = { chat, _ in everBusy = everBusy || chat.isBusy || chat.status.isRunning }
            await chat.startOnce()
            return (chat, { raw }, { everBusy })
        }
        func count(_ events: [ChatEvent], _ match: (ChatEvent) -> Bool) -> Int { events.count(where: match) }
        let started = { (e: ChatEvent) in if case .turnStarted = e { true } else { false } }
        let history = { (e: ChatEvent) in if case .replayed = e { true } else { false } }

        // Nothing held here: the whole log, one history.
        let (first, raw, busy) = await open()
        #expect(await until { rows(first, .answer).count == turns })
        #expect(count(raw(), history) == 1 && count(raw(), started) == 0 && !busy() && !first.isBusy)
        // The composer works at once.
        #expect(first.sendFromLink("next"))
        #expect(await until { rows(first, .answer).last == "Hi: next" && !first.isBusy })
        connection.cache.flush()

        // Closed (the box closes it, this Mac keeps its copy), then opened again from History.
        first.close()
        #expect((await connection.call(hc.id, .close)).ok)
        connection.cache.closed(chat: hc.id, open: [])
        connection.cache.flush()
        #expect(connection.cache.events(chat: hc.id).items.count >= 4 * turns)
        let back = rig.host.apply(.control(.historyOpen, ControlArgs(sessionId: hc.id)), id: "h1", control: .full) { _ in }
        #expect(back?.ok == true && back?.chatId == hc.id)
        let (again, rawAgain, busyAgain) = await open()
        #expect(await until { rows(again, .answer).count == turns + 1 })
        let shown = rawAgain().filter(history)
        // The copy at once; then only what came since (the close's own end of things), if anything.
        #expect((1...2).contains(shown.count) && count(rawAgain(), started) == 0 && !busyAgain() && !again.isBusy)
        if shown.count == 2, case .replayed(let since) = shown[1] { #expect(since.count < 20) }
        #expect(again.sendFromLink("more"))
        // (The stand-in CLI names each answer's block by its own count of calls: this one's joins
        // the row of the last, from the CLI before it.)
        #expect(await until { rows(again, .answer).last?.hasSuffix("Hi: more") == true && !again.isBusy })
        again.close()
    }

    /// A box chat on a session its CLI resumed (one opened from History, woken, copied or moved:
    /// a resumed Claude CLI never says its id) has its wheel here as a Mac chat does: the session
    /// and the context's fill and window reach this chat, live, after a compaction, opened again
    /// from what this Mac keeps, and after a rollback starts the box's log again.
    @Test(arguments: ["claude", "codex"]) func aResumedBoxChatShowsItsWheel(_ cli: String) async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        rig.silentResume = true
        let provider = try #require(Registry.provider(cli))
        rig.sessions[cli] = [SessionSummary(id: "past1", agent: provider.historyAgent, title: "Old work", updated: .now)]
        let connection = rig.connection()
        connection.retain()
        defer { connection.release() }
        #expect(await until { connection.isOnline && connection.marksLive })
        let window = HostDaemon.windowID(rig.folder.path)
        guard case .success(let opened) = await connection.history(.historyOpen, ControlArgs(windowId: window, provider: cli, sessionId: "past1")),
            let chatId = opened.chatId
        else { Issue.record("not opened"); return }

        func wheel(_ chat: Chat, _ used: Int) -> Bool {
            chat.sessionId == "past1" && chat.context.usage?.used == used && chat.context.usage?.window == 200_000 && chat.context.fraction != nil
        }
        let (chat, _) = rig.chat(connection, id: chatId, provider: provider)
        await chat.startOnce()
        #expect(await until { wheel(chat, 30_000) })
        #expect(chat.canCompact)
        // Compacted from the wheel: the new fill reads here.
        chat.compact()
        #expect(await until { rig.cli.calls.contains("compact") && wheel(chat, 4_000) && !chat.context.compacting })
        #expect(chat.sendFromLink("hello"))
        #expect(await until { rows(chat, .answer) == ["Hi: hello"] && !chat.isBusy })

        // A rollback starts the box's log again: the session and the window go on in it.
        let message = try #require(chat.transcriptView.entries.first { $0.kind == .user })
        chat.rollBack(message)
        #expect(await until { rows(chat, .user) == ["first"] && wheel(chat, 4_000) })
        let hc = try #require(rig.host.chat(chatId))
        let seq = hc.stream.seq
        connection.cache.flush()
        chat.close()

        // Opened again (Kore again): what this Mac keeps, then the catch-up.
        let second = rig.connection()
        second.retain()
        defer { second.release() }
        let (again, _) = rig.chat(second, id: chatId, provider: provider)
        await again.startOnce()
        #expect(await until { wheel(again, 4_000) })
        again.close()
        // A Mac with nothing kept reads the new log whole.
        let fresh = rig.connection()
        fresh.retain()
        defer { fresh.release() }
        let (third, _) = rig.chat(fresh, id: chatId, provider: provider)
        try? FileManager.default.removeItem(at: rig.root.appendingPathComponent("cache"))
        await third.startOnce()
        #expect(await until { wheel(third, 4_000) && rows(third, .user) == ["first"] })
        #expect(hc.stream.seq >= seq)
        third.close()
    }

    /// A phone goes back to a message on a box chat (its control, not this Mac's call): the box's
    /// log starts again from what's left, so this Mac's tab, a Mac reading it with nothing kept,
    /// and the next turn all go on from the cut, as the CLI does.
    @Test(arguments: ["claude", "codex"]) func aPhonesRollbackReachesTheMac(_ cli: String) async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let provider = try #require(Registry.provider(cli))
        let connection = rig.connection()
        connection.retain()
        defer { connection.release() }
        #expect(await until(30) { connection.isOnline })
        // A turn said on the box first: this Mac's tab takes it as its catch-up's history, and
        // its own turn after that live.
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: nil))
        let chatId = hc.id
        _ = rig.host.apply(.send(chatId: chatId, text: "one"), id: "p1", control: .act) { _ in }
        #expect(await until(30) { hc.chat.map { rows($0, .answer) == ["Hi: one"] && !$0.isBusy } ?? false })
        let (chat, _) = rig.chat(connection, id: chatId, provider: provider)
        await chat.startOnce()
        #expect(await until(30) { rows(chat, .answer) == ["Hi: one"] })
        #expect(chat.sendFromLink("two"))
        #expect(await until(30) { rows(chat, .answer) == ["Hi: one", "Hi: two"] && !chat.isBusy })
        let boxChat = try #require(hc.chat)
        let two = try #require(boxChat.transcriptView.entries.first { $0.kind == .user && $0.text == "two" })
        let log = hc.stream.id

        // The phone (an act grant) goes back to “two”.
        var answered: LinkMessage.Result?
        let now = rig.host.apply(.control(.chatRollback, ControlArgs(chatId: chatId, entryId: two.id.uuidString)), id: "r1", control: .act) {
            answered = $0
        }
        #expect(now == nil, "\(String(describing: now))")
        guard now == nil else { return }
        #expect(await until(30) { answered?.ok == true })
        #expect(await until(30) { rows(boxChat, .user) == ["first"] && hc.stream.id != log })
        #expect(rig.cli.calls.contains("rollback \(two.source ?? "-")"))
        // This Mac's tab matches the box, and the next turn follows the cut.
        #expect(await until(30) { rows(chat, .user) == ["first"] && rows(chat, .answer) == ["Hi: first"] }, "\(rows(chat, .user)) \(rows(chat, .answer))")
        #expect(chat.sendFromLink("three"))
        #expect(await until(30) { rows(chat, .answer) == ["Hi: first", "Hi: three"] && !chat.isBusy })
        #expect(rows(chat, .user) == ["first", "three"])
        chat.close()

        // A Mac with nothing kept reads the new log whole: the same.
        let fresh = rig.connection()
        fresh.retain()
        defer { fresh.release() }
        let (other, _) = rig.chat(fresh, id: chatId, provider: provider)
        try? FileManager.default.removeItem(at: rig.root.appendingPathComponent("cache"))
        await other.startOnce()
        #expect(await until(30) { rows(other, .user) == ["first", "three"] && rows(other, .answer) == ["Hi: first", "Hi: three"] })
        other.close()
    }

    /// A box's log kept from before it said the session (an older kore-host's) says it when a
    /// client follows, without a word from the CLI.
    @Test func aLogWithoutTheSessionSaysItAtTheFollow() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        rig.silentResume = true
        rig.sessions["claude"] = [SessionSummary(id: "past1", agent: .claude, title: "Old work", updated: .now)]
        let connection = rig.connection()
        connection.retain()
        defer { connection.release() }
        #expect(await until { connection.isOnline && connection.marksLive })
        let window = HostDaemon.windowID(rig.folder.path)
        guard case .success(let opened) = await connection.history(.historyOpen, ControlArgs(windowId: window, provider: "claude", sessionId: "past1")),
            let hc = opened.chatId.flatMap(rig.host.chat)
        else { Issue.record("not opened"); return }
        #expect(hc.stream.isEmpty)
        // Its log as an older box kept it: no session in it.
        let session = hc.stream.session
        hc.stream.session = { nil }
        for event: ChatEvent in [
            .userMessage(text: "hi", attachments: [], id: "m1"), .turnStarted("t1", origin: .user, at: .now), .text("b1", .answer, "hello"),
            .turnFinished("t1", .completed, duration: nil),
            .contextUsage(ContextUsage(used: 50_000, window: 200_000, autoCompacts: true, at: .now)),
        ] { hc.stream.add(event, by: nil) }
        hc.stream.session = session
        let (chat, _) = rig.chat(connection, id: hc.id)
        await chat.startOnce()
        #expect(await until { chat.sessionId == "past1" && chat.context.fraction == 0.25 })
        #expect(rig.made.isEmpty)
        #expect(rows(chat, .answer) == ["hello"] && !chat.isBusy)
        chat.close()
    }

    @Test func thePolicyHoldsFromTheMac() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let connection = rig.connection()
        connection.retain()
        #expect(await until { connection.isOnline })
        let (chat, backend) = rig.chat(connection, id: nil)
        await chat.startOnce()
        let link = try #require(backend())
        // Full access from a full-control Mac is allowed since 0.3.8 (BoxFullAccessTests covers who may).
        await #expect(throws: HostRefusal.self) { _ = try await link.send("!ls", files: [], queued: nil, id: "x1") }
        await #expect(throws: HostRefusal.self) { try await link.setRemoteControl(true) }
        await link.respond(to: "nope", .allowAlways)
        // Nothing refused reached a CLI on the box (it may not have started one at all).
        #expect(!rig.made.flatMap(\.calls).contains { $0.hasPrefix("send") || $0.hasPrefix("respond") })
        // Remote control shows unavailable here, as the box's capabilities say.
        #expect(!link.offers("setRemoteControl") && link.offers("rollback"))
        chat.close()
        connection.release()
    }

    @Test func aBoxChatsOwnOperationsGoThroughTheLinkAndStayOnTheBox() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let connection = rig.connection()
        connection.retain()
        #expect(await until { connection.isOnline })
        #expect(connection.keepsHistory)
        let (chat, backend) = rig.chat(connection, id: nil)
        await chat.startOnce()
        #expect(chat.sendFromLink("one"))
        #expect(await until { rows(chat, .answer) == ["Hi: one"] && !chat.isBusy })
        let link = try #require(backend())
        let hc = try #require(link.chatId.flatMap(rig.host.chat))

        // Always allow: offered by the box's CLI, and here as on a Mac chat (a full grant).
        rig.cli.sink.yield(.approvalRequested(Approval(id: "ap9", title: "Run ls", detail: nil, body: nil, canAlwaysAllow: true, questions: [])))
        #expect(await until { chat.approvals.pending.first?.id == "ap9" })
        #expect(chat.approvals.pending.first?.canAlwaysAllow == true)
        #expect(chat.approvals.pending.first?.alwaysAllowNote == nil)

        // Rename: through `chat.call`, kept on the box (its list and other Macs read it there).
        chat.rename("Release plan")
        #expect(await until { hc.record.title == "Release plan" })
        // Fork: its start from the box, then a new chat there from that point, titled.
        let message = try #require(chat.transcriptView.entries.first { $0.kind == .user })
        guard case .pending(let point)? = await chat.forkStart(message) else { Issue.record("no fork point"); return }
        let fork = LinkChatBackend(
            connection: connection, provider: .claude, folder: rig.folder.path, chatId: nil,
            making: .init(forkFrom: point.from, forkAt: point.at, title: "Release plan (fork)"))
        try await fork.start()
        let forked = try #require(fork.chatId.flatMap(rig.host.chat))
        #expect(forked.record.forkFrom == "s1" && forked.record.forkAt == message.source && forked.record.title == "Release plan (fork)")
        await fork.close()

        // The point and the draft: kept on the box.
        chat.setAutoCompact(70)
        #expect(await until { hc.record.autoCompact == 70 })
        link.keepDraft("/review half a thought")
        #expect(await until { hc.record.draft == "/review half a thought" })

        // Another client's changes reach this chat.
        var point2: Int?? = nil
        var draft: String?
        var tier: String?? = nil
        link.onAutoCompact = { point2 = .some($0) }
        link.onDraft = { draft = $0 }
        link.onArsenal = { tier = .some($0) }
        let args = { (a: ControlArgs) -> ControlArgs in var a = a; a.chatId = hc.id; return a }
        _ = rig.host.apply(.control(.chatSetAutoCompact, args(ControlArgs(at: 50))), id: "p1", control: .act) { _ in }
        _ = rig.host.apply(.control(.chatSetDraft, args(ControlArgs(text: "from elsewhere"))), id: "p2", control: .act) { _ in }
        _ = rig.host.apply(.control(.chatSetArsenal, args(ControlArgs(tier: "drive"))), id: "p3", control: .full) { _ in }
        #expect(await until { point2 == .some(50) && draft == "from elsewhere" && tier == .some("drive") })

        // History: the box's past sessions, opened as a box chat; renamed and archived there.
        rig.sessions["claude"] = [SessionSummary(id: "past1", agent: .claude, title: "Old work", updated: Date(timeIntervalSince1970: 1_700_000_000))]
        let window = HostDaemon.windowID(rig.folder.path)
        // The open chats (this one, its fork) too, as open ones.
        let listed = await connection.closedChats(windowId: window)
        #expect(listed.filter { !$0.open }.map(\.id) == ["past1"] && listed.contains { $0.id == hc.id && $0.open })
        guard case .success = await connection.history(.historyRename, ControlArgs(title: "Older work", sessionId: "past1")) else {
            Issue.record("not renamed"); return
        }
        #expect(await connection.closedChats(windowId: window).filter { !$0.open }.map(\.title) == ["Older work"])
        guard case .success(let opened) = await connection.history(.historyOpen, ControlArgs(windowId: window, provider: "claude", sessionId: "past1"))
        else { Issue.record("not opened"); return }
        #expect(opened.chatId.flatMap(rig.host.chat)?.record.session == "past1")
        guard case .failure(let refusal) = await connection.history(.historyOpen, ControlArgs(windowId: window, provider: "claude", sessionId: "nope"))
        else { Issue.record("an unknown session opened"); return }
        #expect(refusal.message.contains("history"))

        chat.close()
        connection.release()
    }

    @Test func anActGrantIsToldItOnlyWatches() async throws {
        let rig = try BoxRig(control: .act)
        defer { rig.finish() }
        let connection = rig.connection()
        connection.retain()
        #expect(await until { connection.isOnline })
        #expect(!connection.streams)
        let backend = LinkChatBackend(connection: connection, provider: .claude, folder: rig.folder.path, chatId: "x", model: nil)
        let log = EventLog(backend.events)
        try await backend.start()
        #expect(await until { log.events.contains { if case .notice(let text, true) = $0 { text.contains("only watch") } else { false } } })
        connection.release()
    }

    @Test func aBoxChatsRequestsCountInKoresShare() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let paths = UsagePaths(
            support: rig.root.appendingPathComponent("usage"), caches: rig.root.appendingPathComponent("caches"),
            claudeProjects: rig.root.appendingPathComponent("projects"), codexSessions: rig.root.appendingPathComponent("sessions"))
        func usage() -> KoreUsage { KoreUsage(paths: paths, added: { _ in [] }) }
        rig.usage = usage()
        let connection = rig.connection()
        connection.retain()
        #expect(await until { connection.isOnline })
        let (chat, backend) = rig.chat(connection, id: nil)
        await chat.startOnce()
        #expect(chat.sendFromLink("one"))
        #expect(await until { rows(chat, .answer) == ["Hi: one"] && !chat.isBusy })
        let chatId = try #require(backend()?.chatId)
        // Nothing of it shows in the chat.
        let reading = PlanReading(
            account: PlanAccount(access: .plan),
            limits: PlanLimits(bars: [PlanLimit(title: "Session", used: 20, resetsAt: Date().addingTimeInterval(3600), window: 5 * 3600)]))
        var share: KoreShare?
        for _ in 0..<50 {
            share = await rig.usage?.shares(for: reading, cli: "claude")?.limits["Session"]
            if share?.kore ?? 0 > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        // The plan's use in the window was all Kore's box chat, counted once.
        #expect(share?.kore == 20)
        #expect(share?.chats.map(\.id) == ["local/" + chatId])
        #expect(share?.chats.first?.box == "local")
        // The box window's popup reads the same, worked out here: nothing from the box's side.
        let boxShares = await backend()?.koreShares(for: reading)
        #expect(boxShares?.limits == (await rig.usage?.shares(for: reading, cli: "claude"))?.limits)
        // A box signed in to another login: its chat isn't this one's.
        let other = PlanReading(account: PlanAccount(email: "other@example.com", access: .plan), limits: reading.limits)
        #expect(await rig.usage?.shares(for: other, cli: "claude")?.limits["Session"]?.chats.isEmpty == true)
        // Kept across a restart of the Mac's usage.
        let again = await usage().shares(for: reading, cli: "claude")?.limits["Session"]
        #expect(again?.kore == 20)
        chat.close()
        connection.release()
    }
}
