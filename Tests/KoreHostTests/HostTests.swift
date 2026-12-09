import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// A box host in a folder of its own, a client on its socket, and a CLI stand-in.
@MainActor
final class HostRig {
    let root: URL
    let paths: HostPaths
    let folder: URL
    var host: HostDaemon

    init() throws {
        // Short: a Unix socket's path is at most 104 bytes.
        root = URL(fileURLWithPath: "/tmp/kh-\(UUID().uuidString.prefix(8))")
        folder = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        paths = HostPaths(environment: [
            "HOME": root.path, "XDG_STATE_HOME": root.appendingPathComponent("state").path,
            "XDG_RUNTIME_DIR": root.appendingPathComponent("run").path, "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
        ])
        try HostConfig(folders: [folder.path]).save(paths.config)
        host = HostDaemon.forTest(paths: paths)
        stubSessions()
    }

    /// The past sessions each CLI lists for a folder (no real CLI is asked).
    var sessions: [String: [SessionSummary]] = [:]

    private func stubSessions() {
        host.pastSessions = { [weak self] provider, _ in await MainActor.run { self?.sessions[provider.id] } ?? [] }
    }

    func restart() {
        host.stop()
        host = HostDaemon.forTest(paths: paths)
        stubSessions()
    }

    func finish() {
        host.stop()
        try? FileManager.default.removeItem(at: root)
    }
}

/// A test client: frames in, decoded.
@MainActor
final class Client {
    let socket: HostSocket
    var got: [LinkMessage] = []
    /// Every frame as it came, for the fields `LinkMessage` doesn't read.
    var raws: [Data] = []
    var ended = false

    init(_ path: URL) throws {
        socket = try HostListener.connect(to: path.path)
        socket.start(
            max: LinkFrame.outboundMax,
            frame: { [weak self] data in
                self?.raws.append(data)
                if let m = try? LinkMessage.decode(data) { self?.got.append(m) }
            },
            ended: { [weak self] in self?.ended = true })
    }

    func hello(grant: Grant?, secret: String? = nil, clisHash: String? = nil, commandLists: [String]? = nil, at: LinkMessage.Cursor? = nil) {
        guard case .challenge(let nonce)? = got.first else { return }
        let key = Data(base64Encoded: secret ?? grant?.secret ?? "") ?? Data()
        socket.send(
            .hello(
                proto: LinkProto.version, client: .init(name: "test", build: "1", clisHash: clisHash, commandLists: commandLists, at: at), proof: LinkProof.proof(secret: key, nonce: nonce),
                grant: grant?.name))
    }
}

enum Waited: Error { case timeout }

@MainActor
func until(_ check: () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(30)
    while !check() {
        guard ContinuousClock.now < end else { throw Waited.timeout }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// A CLI that answers each message with one line, as the real ones' events say it.
@MainActor
final class StandIn: ChatBackend {
    let events: AsyncStream<ChatEvent>
    let sink: AsyncStream<ChatEvent>.Continuation
    var sessionId: String? { "s1" }
    var closed = false
    /// false: its turns stream their answer and never end (a box stopped mid-answer).
    let finishes: Bool
    init(finishes: Bool = true) {
        (events, sink) = AsyncStream.makeStream()
        self.finishes = finishes
    }
    func start() async throws { sink.yield(.sessionIdentified("s1")) }
    func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
        let turn = "t\(Int.random(in: 0..<1_000_000))"
        sink.yield(.turnStarted(turn, origin: .user, at: .now))
        sink.yield(.text("b-\(turn)", .answer, "Hi: " + text))
        if finishes { sink.yield(.turnFinished(turn, .completed, duration: .seconds(1))) }
        return true
    }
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
    func close() async {
        closed = true
        sink.finish()
    }
}

@Suite("kore-host", .serialized)
@MainActor
struct HostTests {
    @Test func handshakeWithTheGrantGetsWelcomeAndSnapshot() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try Client(rig.paths.socket)
        try await until { !client.got.isEmpty }
        client.hello(grant: grant)
        try await until { client.got.count >= 3 }
        guard case .welcome(let welcome) = client.got[1], case .snapshot(_, let windows, _, _) = client.got[2] else {
            Issue.record("expected welcome and snapshot, got \(client.got)")
            return
        }
        #expect(welcome.host.kind == "box")
        #expect(welcome.proto.minor == LinkProto.boxMinor)
        #expect(welcome.policy.control == .full)
        #expect(windows.map(\.name) == ["work"])
        // A second connection for the same grant takes over: the first is told it was replaced.
        let second = try Client(rig.paths.socket)
        try await until { !second.got.isEmpty }
        second.hello(grant: grant)
        try await until { client.got.contains(.bye(.replaced)) }
        #expect(!second.ended)
    }

    @Test func aWrongProofOrUnknownGrantIsRefused() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .act, socket: rig.paths.socket)
        let wrong = try Client(rig.paths.socket)
        try await until { !wrong.got.isEmpty }
        wrong.hello(grant: grant, secret: LinkProof.random(32))
        try await until { wrong.ended }
        #expect(wrong.got.last == .bye(.auth))
        let unknown = try Client(rig.paths.socket)
        try await until { !unknown.got.isEmpty }
        unknown.hello(grant: Grant(name: "nobody", socket: "", secret: grant.secret, control: .full, created: 0))
        try await until { unknown.ended }
        #expect(unknown.got.last == .bye(.auth))
    }

    @Test func revokingEndsTheConnectionAtItsNextCommand() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let store = GrantStore(rig.paths.grants)
        let grant = try store.allow("laptop", control: .act, socket: rig.paths.socket)
        let client = try Client(rig.paths.socket)
        try await until { !client.got.isEmpty }
        client.hello(grant: grant)
        try await until { client.got.count >= 3 }
        client.socket.send(.cmd(id: "1", .control(.foldersList, ControlArgs())))
        try await until { client.got.contains { if case .result(let r) = $0 { r.id == "1" } else { false } } }
        // No signal: the file is gone, and the next command reads it again.
        store.revoke("laptop")
        client.socket.send(.cmd(id: "2", .control(.foldersList, ControlArgs())))
        try await until { client.ended }
        #expect(client.got.last == .bye(.auth))
    }

    @Test func aLoweredGrantTakesEffectAtTheNextCommandAndAReissueEndsIt() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let store = GrantStore(rig.paths.grants)
        let grant = try store.allow("laptop", control: .act, socket: rig.paths.socket)
        let client = try Client(rig.paths.socket)
        try await until { !client.got.isEmpty }
        client.hello(grant: grant)
        try await until { client.got.count >= 3 }
        // Lowered by hand in the file, same secret: the next command is a watch grant's.
        var lowered = grant
        lowered.control = .watch
        try HostPaths.privateFile(JSONEncoder().encode(lowered), to: rig.paths.grants.appendingPathComponent("laptop.json"))
        client.socket.send(.cmd(id: "1", .control(.foldersList, ControlArgs())))
        try await until { client.got.contains { if case .result(let r) = $0 { r.id == "1" } else { false } } }
        let answer = client.got.compactMap { if case .result(let r) = $0, r.id == "1" { r } else { nil } }.first
        #expect(answer?.code == .deniedControl)
        #expect(store.current("laptop", secret: grant.secret)?.control == .watch)
        // `allow` again: a new secret, and the old connection ends.
        try store.allow("laptop", control: .full, socket: rig.paths.socket)
        #expect(store.current("laptop", secret: grant.secret) == nil)
        client.socket.send(.cmd(id: "2", .control(.foldersList, ControlArgs())))
        try await until { client.ended }
    }

    @Test func aSecondDaemonOnTheSameFolderStopsAndLeavesTheSocket() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        #expect(HostLock.held(rig.paths.lock))
        let second = HostDaemon.forTest(paths: rig.paths)
        #expect(throws: HostLockError.self) { try second.start() }
        second.stop()
        // The first still listens, on the same socket, with its pid file.
        #expect(FileManager.default.fileExists(atPath: rig.paths.socket.path))
        #expect(FileManager.default.fileExists(atPath: rig.paths.pid.path))
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .act, socket: rig.paths.socket)
        let client = try Client(rig.paths.socket)
        try await until { !client.got.isEmpty }
        client.hello(grant: grant)
        try await until { client.got.count >= 3 }
        // Once it stops, the lock is free again.
        rig.host.stop()
        #expect(!HostLock.held(rig.paths.lock))
        let third = HostDaemon.forTest(paths: rig.paths)
        try third.start()
        third.stop()
    }

    @Test func aChatsLogKeepsItsEntriesAcrossARestart() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        let backend = StandIn()
        rig.host.services.backend = { _, _ in backend }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku"))
        let result = rig.host.apply(.send(chatId: hc.id, text: "hello"), id: "1", control: .act) { _ in }
        #expect(result?.ok == true)
        // The turn ended and its answer was sent done: what's shown is final, however slow the Mac.
        try await until { hc.entries.contains { $0.kind == .answer && $0.text == "Hi: hello" && $0.done } }
        try await until { hc.record.session == "s1" }
        let shown = hc.entries
        rig.restart()
        let back = try #require(rig.host.chat(hc.id))
        #expect(back.entries == shown)
        #expect(back.record.session == "s1")
        #expect(back.record.modelId == "haiku")
        #expect(!back.cliRunning)
    }

    /// The box stops while an answer still streams (an update's restart): its log keeps the
    /// answer as clients were last sent it (0.3.11 gate: it kept only the question).
    @Test func aRestartMidAnswerKeepsWhatWasShown() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        let backend = StandIn(finishes: false)
        rig.host.services.backend = { _, _ in backend }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku"))
        #expect(rig.host.apply(.send(chatId: hc.id, text: "hello"), id: "1", control: .act) { _ in }?.ok == true)
        try await until { hc.entries.contains { $0.kind == .answer && $0.text == "Hi: hello" } }
        let shown = hc.entries
        #expect(shown.contains { $0.kind == .answer && !$0.done })
        rig.restart()
        let back = try #require(rig.host.chat(hc.id))
        #expect(back.entries == shown)
    }

    @Test func anIdleChatsCLIStopsAndTheCapHolds() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        rig.host.idleAfter = 0.05
        rig.host.maxRunning = 1
        var made: [StandIn] = []
        rig.host.services.backend = { _, _ in
            let backend = StandIn()
            made.append(backend)
            return backend
        }
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        _ = rig.host.apply(.send(chatId: a.id, text: "one"), id: "1", control: .act) { _ in }
        try await until { a.entries.contains { $0.kind == .answer } }
        try await until { !a.cliRunning }
        try await until { made.first?.closed == true }
        // The cap: a second chat's send stops the first's idle CLI to make room.
        rig.host.idleAfter = 600
        _ = rig.host.apply(.send(chatId: a.id, text: "two"), id: "2", control: .act) { _ in }
        try await until { a.entries.filter { $0.kind == .answer }.count >= 1 && a.cliRunning }
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        try await until { a.idle }
        _ = rig.host.apply(.send(chatId: b.id, text: "three"), id: "3", control: .act) { _ in }
        #expect(!a.cliRunning)
        #expect(b.cliRunning)
    }

    @Test func aFullGrantMayRaiseTheModeAndAnActGrantMayNot() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        #expect(HostMeta.modeID(hc) == "default")
        let refused = rig.host.apply(.setMode(chatId: hc.id, modeId: "auto"), id: "1", control: .act) { _ in }
        #expect(refused?.code == .raiseMode)
        #expect(!HostMeta.meta(hc).allowedModeIds.contains("auto"))
        let raised = rig.host.apply(.setMode(chatId: hc.id, modeId: "auto"), id: "2", control: .full) { _ in }
        #expect(raised?.ok == true)
        #expect(HostMeta.modeID(hc) == "auto")
        #expect(hc.record.mode == "auto")
        #expect(!HostMeta.meta(hc, raise: true).allowedModeIds.contains("bypassPermissions"))
        // A phone's raise stops at Auto, even under a full grant (a Mac's may go to Full access).
        #expect(rig.host.apply(.setMode(chatId: hc.id, modeId: "bypassPermissions"), id: "5", control: .full, phone: true) { _ in }?.code == .raiseMode)
        // Lowering stays open to an act grant; an unknown mode is refused to anyone.
        #expect(rig.host.apply(.setMode(chatId: hc.id, modeId: "plan"), id: "3", control: .act) { _ in }?.ok == true)
        #expect(rig.host.apply(.setMode(chatId: hc.id, modeId: "nope"), id: "4", control: .full) { _ in }?.code == .invalid)
    }

    /// With Arsenal off (an act grant's sends never say a tier), the server all the same (the Mac
    /// refuses each call under the tier); the paragraph says when Kore's tools act.
    @Test func boxChatsGetTheBoxsInstructionsAndKoreToolsThatActWithArsenal() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        var launched: BackendOptions?
        let backend = StandIn()
        rig.host.services.backend = { _, options in
            launched = options
            return backend
        }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil))
        _ = rig.host.apply(.send(chatId: hc.id, text: "hi"), id: "1", control: .act) { _ in }
        try await until { launched != nil }
        #expect(launched?.agentPass != nil)
        let file = try #require(launched?.instructions)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("through kore-host"))
        #expect(text.contains(ProcessInfo.processInfo.hostName))
        #expect(launched?.agentServer != nil)
        #expect(text.contains("Kore's tools act only while the user has Arsenal on for this chat"))
    }

    @Test func planCardsOfferAutoAcceptToFullControlOnly() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let chat = hc.live(services: rig.host.services)
        let plan = Approval(id: "p", title: "Plan", detail: nil, body: nil, canAlwaysAllow: false, questions: [], plan: "1. Do it")
        let full = HostMeta.card(plan, in: chat, raise: true).actions.first { $0.id == .approvePlanAcceptEdits }
        let standard = HostMeta.card(plan, in: chat).actions.first { $0.id == .approvePlanAcceptEdits }
        #expect(full?.refused == nil)
        #expect(standard?.refused == true)
    }

    @Test func fullAndAskGrantsGetTheControlsAndTheBoxsModels() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let backend = StandIn()
        rig.host.services.backend = { _, _ in backend }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku"))
        // Before the CLI runs: the model it will start on, and no list.
        #expect(HostMeta.meta(hc, raise: true).controls?.modelId == "haiku")
        // A phone (ask) is sent them too: it changes model, effort and the draft.
        #expect(HostMeta.meta(hc).controls?.modelId == "haiku")
        _ = rig.host.apply(.send(chatId: hc.id, text: "hi"), id: "1", control: .act) { _ in }
        try await until { hc.entries.contains { $0.kind == .answer } }
        let models = [
            ModelOption(id: "haiku", name: "Haiku", resolved: "haiku", efforts: ["low", "high"]),
            ModelOption(id: "other", name: "Other", resolved: "other", efforts: ["low"], supportsFastMode: true),
        ]
        backend.sink.yield(.controlsLoaded(src.ChatControls(models: models, model: "haiku", effort: "low", commands: [])))
        backend.sink.yield(.contextUsage(ContextUsage(used: 30_000, window: 200_000, autoCompacts: true, at: .now)))
        try await until { rig.host.clis.first?.models.count == 2 && hc.chat?.context.usage != nil }
        let controls = try #require(HostMeta.meta(hc, raise: true).controls)
        #expect(controls.modelId == "haiku")
        #expect(controls.effort == "low")
        #expect(controls.contextUsed == 30_000)
        #expect(controls.contextWindow == 200_000)
        #expect(controls.contextPct == 15)
        #expect(rig.host.clis.first?.effortScale == ["low", "high"])

        // Effort from a client goes to the chat, and is kept for its next start.
        #expect(rig.host.apply(.control(.chatSetEffort, ControlArgs(chatId: hc.id, level: "high")), id: "2", control: .act) { _ in }?.ok == true)
        #expect(hc.chat?.controls.effort == "high")
        #expect(hc.record.effort == "high")
        #expect(rig.host.apply(.control(.chatSetEffort, ControlArgs(chatId: hc.id, level: "max")), id: "3", control: .act) { _ in }?.code == .invalid)

        // A full grant's snapshot carries the controls and the list; an act grant's (a phone) too;
        // a watch grant's the controls only.
        let store = GrantStore(rig.paths.grants)
        let full = try store.allow("laptop", control: .full, socket: rig.paths.socket)
        let act = try store.allow("second", control: .act, socket: rig.paths.socket)
        let watch = try store.allow("third", control: .watch, socket: rig.paths.socket)
        func snapshot(_ grant: Grant) async throws -> ([ChatMeta], LinkExtras?) {
            let client = try Client(rig.paths.socket)
            try await until { !client.got.isEmpty }
            client.hello(grant: grant)
            try await until { client.got.count >= 3 }
            guard case .snapshot(_, _, let chats, let extras) = client.got[2] else { throw Waited.timeout }
            return (chats, extras)
        }
        let (fullChats, fullExtras) = try await snapshot(full)
        #expect(fullChats.first?.controls?.effort == "high")
        #expect(fullChats.first?.controls?.contextWindow == 200_000)
        #expect(fullExtras?.clis?.first?.models.map(\.id) == ["haiku", "other"])
        #expect(fullExtras?.clis?.first?.models.last?.fast == true)
        let (actChats, actExtras) = try await snapshot(act)
        #expect(actChats.first?.controls?.effort == "high")
        #expect(actExtras?.clis?.first?.models.map(\.id) == ["haiku", "other"])
        let (_, watchExtras) = try await snapshot(watch)
        #expect(watchExtras?.clis == nil)

        // The list and the chat's last controls outlive a restart: a fresh connection has them at once.
        rig.restart()
        #expect(rig.host.clis.first?.models.map(\.id) == ["haiku", "other"])
        let back = try #require(rig.host.chat(hc.id))
        #expect(HostMeta.meta(back, raise: true).controls?.contextUsed == 30_000)
        #expect(HostMeta.meta(back, raise: true).controls?.effort == "high")
    }

    /// Two boxes in one process (only ever so in tests): neither's list reaches the other's chats.
    @Test func aBoxsModelListIsItsOwn() async throws {
        let (mine, theirs) = (try HostRig(), try HostRig())
        defer { mine.finish(); theirs.finish() }
        let backend = StandIn()
        mine.host.services.backend = { _, _ in backend }
        theirs.host.services.backend = { StateCLI($1) }
        let hc = try #require(mine.host.newChat(folder: mine.folder.path, provider: "claude", modelId: "haiku"))
        _ = mine.host.apply(.send(chatId: hc.id, text: "hi"), id: "1", control: .act) { _ in }
        try await until { hc.entries.contains { $0.kind == .answer } }
        let models = [ModelOption(id: "haiku", name: "Haiku", resolved: "haiku", efforts: ["low"]), ModelOption(id: "other", name: "Other", resolved: "other", efforts: ["low"])]
        backend.sink.yield(.controlsLoaded(src.ChatControls(models: models, model: "haiku", effort: "low", commands: [])))
        try await until { mine.host.clis.first?.models.count == 2 }
        let other = try #require(theirs.host.newChat(folder: theirs.folder.path, provider: "claude", modelId: nil))
        _ = theirs.host.apply(.send(chatId: other.id, text: "hi"), id: "2", control: .act) { _ in }
        try await until { theirs.host.clis.first?.models.map(\.id) == ["big", "tiny"] }
        #expect(mine.host.clis.first?.models.map(\.id) == ["haiku", "other"])
    }

    @Test func watchGrantsCantAct() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil))
        let result = rig.host.apply(.send(chatId: hc.id, text: "hi"), id: "1", control: .watch) { _ in }
        #expect(result?.code == .deniedControl)
    }
}
