import AppKit
import Foundation
import HostClient
import KoreCore
import Testing

import AgentTools
@testable import KoreHost
@testable import KoreLink
@testable import KoreUI
@testable import LinkProtocol
@testable import src

/// A box CLI that keeps how it was launched and what it was sent: each message answered at once
/// ("echo: …"), or, when it says "card", stopped on a permission card.
@MainActor
final class LaunchRecorder: ChatBackend {
    let options: BackendOptions
    let events: AsyncStream<ChatEvent>
    let sink: AsyncStream<ChatEvent>.Continuation
    var sent: [String] = []
    private var turn: String?
    var sessionId: String? { "s-recorded" }

    init(_ options: BackendOptions) {
        self.options = options
        (events, sink) = AsyncStream.makeStream()
    }

    func start() async throws { sink.yield(.sessionIdentified("s-recorded")) }
    func noteNextTurn(_ note: String) {}
    func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
        sent.append(text)
        let turn = "t\(sent.count)"
        self.turn = turn
        sink.yield(.turnStarted(turn, origin: .user, at: .now))
        if text.contains("card") {
            sink.yield(.approvalRequested(Approval(id: "ap\(sent.count)", title: "Run ls", detail: "ls", body: nil, canAlwaysAllow: false, questions: [])))
            return true
        }
        sink.yield(.text("b-\(turn)", .answer, "echo: \(text)"))
        sink.yield(.turnFinished(turn, .completed, duration: .seconds(1)))
        self.turn = nil
        return true
    }
    func interrupt() async {
        guard let turn else { return }
        self.turn = nil
        sink.yield(.turnFinished(turn, .interrupted, duration: .seconds(1)))
    }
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
    func compact(instructions: String) async throws {}
    func close() async { sink.finish() }
}

/// `chat.new` with a box's folder, end to end (0.3.11, the box `chat.new` bug): a kore-host in this
/// process, a real box window on this Mac opened through `ArsenalWindows.open`, and the CLI there a
/// recorder. The chat it opens is answered with its id and is the caller's to list, read, wait on,
/// send to, fetch beside, stop and close; it starts in the model and mode asked, or the caller's
/// own mode capped; its card is listed and reported to the caller.
extension AgentChannelTests.NewFolderSilentTests {
    @MainActor final class Launches { var made: [LaunchRecorder] = [] }

    /// The links a box's connection made, the last one in use.
    final class Links: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [Noting] = []
        func add(_ link: Noting) { lock.withLock { made.append(link) } }
        var last: Noting? { lock.withLock { made.last } }
    }

    /// hosts.log's lines while a test runs (`HostLog.tap`).
    final class HostNotes: @unchecked Sendable {
        private let lock = NSLock()
        private var said: [String] = []
        private let tapped = HostLog.tap
        init() { HostLog.tap = { [weak self] line in self?.lock.withLock { self?.said.append(line) } } }
        var lines: [String] { lock.withLock { said } }
        func stop() { HostLog.tap = tapped }
    }

    /// ui.log's events while a test runs (`UILog.tap`).
    @MainActor final class UINotes {
        var events: [(name: String, fields: [String: String])] = []
        private let tapped = UILog.tap
        init() { UILog.tap = { [weak self] name, fields in self?.events.append((name, fields)) } }
        func named(_ name: String) -> [[String: String]] { events.filter { $0.name == name }.map(\.fields) }
        func stop() { UILog.tap = tapped }
    }

    /// A kore-host in this process serving `root`, its user's home (`homeGone`: a home that isn't
    /// there), its CLIs the recorder, listing `models`; linked as a box Kore has.
    @MainActor final class OpenBox {
        let root: URL
        let alias: String
        let host: HostDaemon
        let connection: HostConnection
        let launches = Launches()
        private let links = Links()
        var link: Noting? { links.last }

        init(homeGone: Bool = false, models: [String: [ModelOption]] = [:]) async throws {
            let root = URL(fileURLWithPath: "/tmp/kbo-\(UUID().uuidString.prefix(6))")
            self.root = root
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let paths = HostPaths(environment: [
                "HOME": root.path, "XDG_STATE_HOME": root.appendingPathComponent(".state").path,
                "XDG_RUNTIME_DIR": root.appendingPathComponent(".run").path, "XDG_CONFIG_HOME": root.appendingPathComponent(".config").path,
            ])
            try HostConfig(folders: [root.path]).save(paths.config)
            let host = HostDaemon.forTest(paths: paths)
            host.sessionEnv["HOME"] = homeGone ? root.path + "-gone" : root.path
            host.pastSessions = { _, _ in [] }
            let launches = launches
            host.services.backend = { _, options in
                let made = LaunchRecorder(options)
                launches.made.append(made)
                return made
            }
            self.host = host
            try host.start()
            for (cli, list) in models { host.services.modelsListed(cli, list) }
            let grant = try GrantStore(paths.grants).allow("laptop", control: .full, socket: paths.socket)
            let alias = "kbo-\(UUID().uuidString.prefix(6))"
            self.alias = alias
            let (links, socket) = (links, paths.socket.path)
            connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: root.appendingPathComponent(".cache"))) {
                let link = Noting(MoveDaemonTransport(path: socket, grant: grant))
                links.add(link)
                return link
            }
            HostConnection.adopt(connection)
            connection.retain()
            try #require(await Self.soon { self.connection.phase == .online && !self.connection.windows.isEmpty })
        }

        var name: String { NodeNames.name(alias) }

        /// The box's files carried through a stand-in ssh: what follows `--` and the alias runs
        /// under `sh -c`, here (its paths are all under `root`).
        func ssh() throws -> SyncBox {
            let ssh = root.appendingPathComponent(".fake-ssh")
            try Data("""
                #!/bin/sh
                while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done
                shift; shift
                exec /bin/sh -c "$*"
                """.utf8).write(to: ssh)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
            return SyncBox.via(ssh.path, alias: alias, base: root.path)
        }

        func finish() {
            connection.release()
            HostConnection.forget(alias)
            host.stop()
            try? FileManager.default.removeItem(at: root)
        }

        static func soon(_ seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }
    }

    /// One call as the caller's agent makes it, with its whole data.
    func said(_ rig: Rig, _ name: String, _ args: [String: Any]) async throws -> (ok: Bool, code: String?, message: String, data: [String: Any]) {
        let channel = try #require(AgentChannel.current)
        let line = await channel.boxCall(chat: rig.caller.id.uuidString, name, args)
        let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
        let data = object["data"] as? [String: Any] ?? [:]
        return (object["ok"] as? Bool == true, object["code"] as? String, (data["message"] ?? object["message"]) as? String ?? "", data)
    }

    /// Box windows open through `ArsenalWindows.open` as the app opens them (`Workspace.forBox`),
    /// each on screen as far as Kore can tell.
    func opensBoxWindows(_ rig: Rig, _ seen: Seen) {
        ArsenalWindows.open = { place, quiet in
            seen.opened.append((place, quiet))
            guard case .box(let alias, let path) = place else { return }
            let workspace = Workspace.forBox(BoxBinding(alias: alias, folder: path))
            seen.made.append(workspace)
            rig.show(workspace)
        }
    }

    // MARK: End to end

    @Test(arguments: ["claude", "codex"]) func aBoxChatChatNewOpensIsFoundAndDrivenLikeAnyOther(cli: String) async throws {
        let models = [ModelOption(id: "small-1", name: "Small", resolved: "small-1", efforts: ["low", "high"])]
        let box = try await OpenBox(models: [cli: models])
        let (rig, seen, done) = try rig(cli)
        let ui = UINotes()
        let hosts = HostNotes()
        defer {
            hosts.stop()
            ui.stop()
            for window in seen.made { window.window = nil }
            done()
            box.finish()
        }
        let name = box.name
        ArsenalWindows.boxNames = { [name: box.alias] }
        opensBoxWindows(rig, seen)
        try #require(await OpenBox.soon { !box.connection.models(cli).isEmpty })
        // The caller above Manual: a chat it opens on the box starts there too, not in Manual.
        let mode = cli == "claude" ? "acceptEdits" : "askForApproval"
        rig.caller.setMode(mode, remember: false)
        await rig.caller.modeSettled()
        try #require(rig.caller.controls.mode == mode)
        let provider = try #require(Registry.provider(cli))

        // By its path there, with a model and a first message: answered once the chat exists.
        let first = try await said(rig, "chat.new", ["folder": "\(name):\(box.root.path)", "model": "small-1", "text": "hello"])
        let made = try #require(chat(first.data["chat"] as? String), "\(first)")
        let short = AgentReads.short(made.id.uuidString)
        let window = try #require(ArsenalWindows.shown(.box(alias: box.alias, path: box.root.path)))
        #expect(window.windowName == "\(name) · ~" && seen.opened.count == 1)
        #expect(first.data["short"] as? String == short)
        #expect(
            first.ok && first.message == "Opened a \(provider.name) chat in \(name) · ~ (\(AgentChannel.startsWith(made))). "
                + "Its CLI is starting: the message goes once it's up (kore_wait \(short) waits for it).", "\(first)")
        #expect(AgentChannel.startsWith(made).contains("small-1") && made.controls.mode == mode, "\(AgentChannel.startsWith(made))")
        // Its CLI on the box started on that model and in that mode.
        let waited = try await said(rig, "chat.wait", ["chat": short, "timeout": 10])
        // The wait holds while its CLI starts, and ends with its turn. A helper this chat opened on the box: its CLI
        // reads the ground rule first (the echo shows it).
        #expect(waited.ok && waited.data["timedOut"] as? Bool != true && waited.data["answer"] as? String == "echo: " + HelperRule.applied("hello"), "\(waited)")
        #expect(await OpenBox.soon { made.transcript.entries.contains { $0.kind == .answer && $0.text == "echo: " + HelperRule.applied("hello") } })
        let launch = try #require(box.launches.made.first)
        #expect(box.launches.made.count == 1 && launch.options.model == "small-1" && launch.options.mode == mode, "\(launch.options.model ?? "-") \(launch.options.mode)")
        let boxId = try #require((made.services as? BoxChatServices)?.chatId)
        let record = try #require(box.host.chat(boxId)?.record)
        #expect(record.modelId == "small-1" && record.mode == mode && record.folder == box.root.path, "\(record)")

        // By `~`: the same window, found without the box.
        let again = try await said(rig, "chat.new", ["folder": "\(name):~"])
        let second = try #require(chat(again.data["chat"] as? String), "\(again)")
        #expect(again.ok && seen.opened.count == 1 && AgentReads.workspace(of: second) === window, "\(again)")

        // Listed with its window, by the window's name and by either folder spelling.
        for scope in ["\(name) · ~", "\(name):~", "\(name):\(box.root.path)"] {
            let listed = try await said(rig, "chats.list", ["window": scope])
            let chats = listed.data["chats"] as? [[String: Any]] ?? []
            let windows = listed.data["windows"] as? [[String: Any]] ?? []
            #expect(listed.ok && windows.map { $0["name"] as? String } == ["\(name) · ~"], "\(scope): \(listed)")
            #expect(Set(chats.compactMap { $0["short"] as? String }) == [short, AgentReads.short(second.id.uuidString)], "\(scope): \(chats)")
            #expect(chats.allSatisfy { $0["window"] as? String == "\(name) · ~" && $0["folder"] as? String == "\(name):~" })
        }
        let shown = try await said(rig, "chat.show", ["chat": short])
        #expect(shown.ok && (shown.data["chat"] as? [String: Any])?["id"] as? String == made.id.uuidString, "\(shown)")
        let read = try await said(rig, "tx.read", ["chat": short])
        #expect(read.ok && (read.data["rows"] as? [[String: Any]] ?? []).contains { $0["text"] as? String == "echo: " + HelperRule.applied("hello") }, "\(read)")

        // Sent to and waited on.
        let sent = try await said(rig, "chat.send", ["chat": short, "text": "again"])
        #expect(sent.ok && (sent.message == "Sent." || sent.message.hasPrefix("Queued")), "\(sent)")
        #expect(await OpenBox.soon { made.transcript.entries.contains { $0.kind == .answer && $0.text == "echo: " + HelperRule.applied("again") } && !made.status.isRunning })
        let after = try await said(rig, "chat.wait", ["chat": short, "timeout": 5])
        #expect(after.ok && after.data["answer"] as? String == "echo: " + HelperRule.applied("again"), "\(after)")

        // A file in that folder, by either spelling; a dotfile isn't refused for being one.
        #expect(Workspace.arsenalRoots(on: box.alias) == [box.root.path, "~"])
        let ssh = try box.ssh()
        let reach = FileCarries.shared.reach
        FileCarries.shared.reach = { alias in (box.connection, CarryBox(alias: alias, files: box.connection, ssh: ssh)) }
        defer { FileCarries.shared.reach = reach }
        try Data("notes".utf8).write(to: box.root.appendingPathComponent("notes.txt"))
        try Data("profile".utf8).write(to: box.root.appendingPathComponent(".profile"))
        for path in ["\(name):\(box.root.path)/notes.txt", "\(name):~/notes.txt", "\(name):~/.profile"] {
            let fetched = try await said(rig, "file.fetch", ["path": path])
            #expect(fetched.ok, "\(path): \(fetched)")
        }
        let secret = try await said(rig, "file.fetch", ["path": "\(name):~/.env"])
        #expect(!secret.ok && secret.message.hasSuffix(".env looks like a secret"), "\(secret)")

        // Stopped on a card after the caller's message: listed, and the caller told.
        final class Reports { var lines: [String] = [] }
        let reports = Reports()
        let report = Chat.arsenalReportSend
        Chat.arsenalReportSend = { to, from, sent in
            if to == rig.caller.id, let item = sent.item { reports.lines.append(item) }
            report?(to, from, sent)
        }
        defer { Chat.arsenalReportSend = report }
        let ask = try await said(rig, "chat.send", ["chat": short, "text": "a card please"])
        #expect(ask.ok, "\(ask)")
        #expect(await OpenBox.soon { !made.approvals.pending.isEmpty })
        let cards = try await said(rig, "cards.list", [:])
        #expect(cards.ok && (cards.data["cards"] as? [[String: Any]] ?? []).contains { $0["chat"] as? String == made.id.uuidString }, "\(cards)")
        #expect(await OpenBox.soon { !reports.lines.isEmpty })
        #expect(reports.lines.first?.contains("(\(short)) waiting on a card · ") == true, "\(reports.lines)")

        // Stopped, then closed, by its id.
        let stopped = try await said(rig, "chat.stop", ["chat": short])
        #expect(stopped.ok, "\(stopped)")
        #expect(await OpenBox.soon { !made.status.isRunning && made.approvals.pending.isEmpty })
        let closed = try await said(rig, "chat.close", ["chat": short])
        #expect(closed.ok && chat(made.id.uuidString) == nil, "\(closed)")

        // ui.log: each open pending at dispatch, then its outcome; the window's phases, no paths.
        let news = ui.named("agent-cmd").filter { $0["cmd"] == "chat.new" }
        #expect(news.count == 2 && news.allSatisfy { $0["result"] == "pending" }, "\(news)")
        let outcomes = ui.named("agent-cmd-done")
        #expect(outcomes.count == 2 && outcomes.allSatisfy { $0["result"] == "ok" && $0["cmd"] == "chat.new" && $0["ms"] != nil }, "\(outcomes)")
        let opens = ui.named("arsenal-window")
        #expect(opens.map { $0["result"] } == ["opened", "found"] && opens.allSatisfy { $0["kind"] == "box" && $0["chat_ms"] != nil }, "\(opens)")
        #expect(opens.first?["dial_ms"] != nil && opens.first?["window_ms"] != nil)
        #expect(!(ui.events.flatMap { $0.fields.values }).contains { $0.contains(box.root.path) })
        // hosts.log: the link used for the open, and the window.
        #expect(hosts.lines.contains("\(box.alias) arsenal open linked") && hosts.lines.contains("\(box.alias) arsenal window opened"), "\(hosts.lines)")
    }

    // MARK: Its pieces

    /// A box Kore has whose link isn't up is dialed for the open, `dialWait` at most, and hosts.log
    /// says so; one Kore doesn't have is refused at once.
    @Test func aKnownBoxNotLinkedIsDialedForTheOpen() async throws {
        let box = try await OpenBox()
        let hosts = HostNotes()
        let saved = (ArsenalWindows.knownBox, ArsenalWindows.dialWait)
        defer {
            (ArsenalWindows.knownBox, ArsenalWindows.dialWait) = saved
            hosts.stop()
            box.finish()
        }
        box.connection.release()
        try #require(await OpenBox.soon { box.connection.phase != .online })
        ArsenalWindows.knownBox = { $0 == box.alias ? box.connection : nil }
        let ready = await ArsenalWindows.boxReady(box.alias, "~")
        guard case .success(let folder) = ready else { return #expect(Bool(false), "\(ready)") }
        #expect(folder == box.root.path)
        #expect(hosts.lines.contains("\(box.alias) arsenal open dial") && hosts.lines.contains("\(box.alias) arsenal open dialed"), "\(hosts.lines)")
        // Not reached within the wait: said so.
        try #require(await OpenBox.soon { !box.connection.inUse })
        box.host.stop()
        try #require(await OpenBox.soon { box.connection.phase != .online })
        ArsenalWindows.dialWait = .milliseconds(200)
        let down = await ArsenalWindows.boxReady(box.alias, "~")
        guard case .failure(let refusal) = down else { return #expect(Bool(false), "\(down)") }
        #expect(refusal.message == ArsenalWindows.notConnected(box.alias).message)
        #expect(hosts.lines.contains { $0.hasPrefix("\(box.alias) arsenal open dial failed") }, "\(hosts.lines)")
        // A box Kore doesn't have: nothing dialed.
        let unknown = await ArsenalWindows.boxReady("nobox", "~")
        guard case .failure = unknown else { return #expect(Bool(false), "\(unknown)") }
        #expect(hosts.lines.contains { $0.hasPrefix("nobox arsenal open refused") }, "\(hosts.lines)")
    }

    /// `~` on a box is its home: from its windows, with no listing, when a window shows a folder
    /// under it; else from a listing of the home, whose refusal is said in the box's words.
    @Test func tildeIsTheBoxsHomeAndARefusalSaysTheBoxsReason() async throws {
        let home = try await OpenBox()
        let before = home.link?.homeListings ?? 0
        guard case .success(let folder) = await ArsenalWindows.boxReady(home.alias, "~") else { return #expect(Bool(false)) }
        #expect(folder == home.root.path && home.link?.homeListings == before)
        home.finish()
        // Its folder not under its home (a home that isn't there): the box's own words.
        let other = try await OpenBox(homeGone: true)
        defer { other.finish() }
        let refused = await ArsenalWindows.boxReady(other.alias, "~")
        guard case .failure(let refusal) = refused else { return #expect(Bool(false), "\(refused)") }
        let lead = "~ isn't a folder on \(other.name): "
        #expect(refusal.message.hasPrefix(lead) && refusal.message.count > lead.count + 1, "\(refusal.message)")
    }

    /// The caller gone before its window was ready: the chat is made and kept all the same, and
    /// the log says the caller went.
    @Test func aChatIsMadeAndKeptWhenItsCallerWentFirst() async throws {
        let (rig, seen, done) = try rig("claude")
        let ui = UINotes()
        let alias = "kgo-\(UUID().uuidString.prefix(6))"
        let connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: URL(fileURLWithPath: "/tmp/\(alias)")))
        HostConnection.adopt(connection)
        defer {
            ui.stop()
            for window in seen.made { window.window = nil }
            done()
            HostConnection.forget(alias)
        }
        final class Held { var go: CheckedContinuation<Void, Never>? }
        let held = Held()
        ArsenalWindows.boxNames = { [alias: alias] }
        ArsenalWindows.boxReady = { _, path in
            await withCheckedContinuation { held.go = $0 }
            return .success(path)
        }
        ArsenalWindows.open = { place, _ in
            guard case .box(let alias, let path) = place else { return }
            let binding = BoxBinding(alias: alias, folder: path)
            let workspace = Workspace(folder: binding.folderURL, restore: false, box: binding)
            seen.made.append(workspace)
            rig.show(workspace)
        }
        // No link dialed for it: the box's looks are the fake's.
        let known = ArsenalWindows.knownBox
        ArsenalWindows.knownBox = { _ in nil }
        defer { ArsenalWindows.knownBox = known }
        let channel = try #require(AgentChannel.current)
        let (socket, pass) = (rig.socket, rig.caller.agentPass)
        let client = try #require(await off { () -> AgentTestClient? in
            guard let client = AgentTestClient(path: socket), client.hello(pass: pass)?["type"] as? String == "welcome" else { return nil }
            client.send(["type": "cmd", "id": "n1", "cmd": "chat.new", "args": ["folder": "\(alias):/home/me/app"]])
            return client
        })
        try #require(await OpenBox.soon { held.go != nil })
        await off { client.close() }
        try #require(await OpenBox.soon { channel.connections == 0 })
        held.go?.resume()
        #expect(await OpenBox.soon { seen.made.first?.tabs.contains { $0.chat != nil } == true })
        let made = try #require(seen.made.first?.tabs.compactMap(\.chat).first)
        #expect(AgentReads.chats(own: rig.caller.id.uuidString).contains { $0.id == made.id.uuidString })
        #expect(made.arsenalStarted(by: rig.caller))
        #expect(ui.named("agent-cmd-done").map { $0["result"] } == ["caller-gone"], "\(ui.events.map(\.name))")
    }

    /// A Mac folder's open logs the same: pending at dispatch, then its outcome, ok or the code.
    @Test(arguments: ["claude", "codex"]) func aFolderOpenIsLoggedPendingThenAsItWent(cli: String) async throws {
        let (rig, _, done) = try rig(cli)
        let ui = UINotes()
        defer {
            ui.stop()
            done()
        }
        let other = try rig.other("b", [])
        let opened = try await said(rig, "chat.new", ["folder": other.folder.path])
        #expect(opened.ok, "\(opened)")
        let missing = try await said(rig, "chat.new", ["folder": rig.root.appendingPathComponent("nope").path])
        #expect(!missing.ok && missing.code == "no_window", "\(missing)")
        #expect(ui.named("agent-cmd").filter { $0["cmd"] == "chat.new" }.map { $0["result"] } == ["pending", "pending"])
        #expect(ui.named("agent-cmd-done").map { $0["result"] } == ["ok", "no_window"], "\(ui.named("agent-cmd-done"))")
        #expect(ui.named("arsenal-window").map { "\($0["kind"] ?? "-") \($0["result"] ?? "-")" } == ["mac found", "mac failed"])
    }

    /// A window an agent opens doesn't take a full-screen space of its own; one it found open is
    /// left as it was.
    @Test(arguments: ["claude", "codex"]) func aWindowAnAgentOpensIsNeverItsOwnFullScreenSpace(cli: String) async throws {
        let (rig, seen, done) = try rig(cli)
        defer { done() }
        let other = try rig.other("b", [])
        _ = try await said(rig, "chat.new", ["folder": other.folder.path])
        let c = try folder(rig, "c")
        let fresh = try await said(rig, "chat.new", ["folder": c.path])
        #expect(fresh.ok && seen.opened.count == 1, "\(fresh)")
        let opened = try #require(ArsenalWindows.shown(.mac(ArsenalFetch.real(c.path)))?.window)
        #expect(opened.collectionBehavior.contains(.fullScreenAuxiliary) && !opened.collectionBehavior.contains(.fullScreenPrimary))
        #expect(other.window?.collectionBehavior.contains(.fullScreenAuxiliary) == false)
    }

    /// A folder's window opened again while its old workspace lingers: one window is Kore's, the
    /// newest, and the chat goes there, so every read finds it.
    @Test(arguments: ["claude", "codex"]) func aStaleWorkspaceOfTheFolderNeverTakesTheChat(cli: String) async throws {
        let (rig, _, done) = try rig(cli)
        defer { done() }
        var stale: [Workspace] = []
        for _ in 0..<6 { stale.append(try rig.other("b", [])) }
        let newest = try rig.other("b", [])
        #expect(Workspace.openWindows().filter { $0.folder == newest.folder }.map(ObjectIdentifier.init) == [ObjectIdentifier(newest)])
        #expect(ArsenalWindows.shown(.mac(ArsenalFetch.real(newest.folder.path))) === newest)
        #expect(Workspace.arsenalRoots(on: nil).filter { $0 == newest.folder.path }.count == 1)
        let made = try await said(rig, "chat.new", ["folder": newest.folder.path])
        let id = try #require(made.data["chat"] as? String, "\(made)")
        #expect(newest.tabs.contains { $0.chat?.id.uuidString == id } && stale.allSatisfy { !$0.tabs.contains { $0.chat?.id.uuidString == id } })
        let read = try await said(rig, "tx.read", ["chat": AgentReads.short(id)])
        #expect(read.ok, "\(read)")
    }
}
