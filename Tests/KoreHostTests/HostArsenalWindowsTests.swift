import AgentTools
import Foundation
import KoreCore
import Synchronization
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@MainActor
final class ForkStandIn: ChatBackend {
    let events: AsyncStream<ChatEvent>
    let sink: AsyncStream<ChatEvent>.Continuation
    var sessionId: String? { "s-fork" }
    init() { (events, sink) = AsyncStream.makeStream() }
    func start() async throws { sink.yield(.sessionIdentified("s-fork")) }
    func noteNextTurn(_ note: String) {}
    func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
        sink.yield(.turnStarted("t-\(text)", origin: .user, at: .now))
        sink.yield(.text("b-\(text)", .answer, "done \(text)"))
        sink.yield(.turnFinished("t-\(text)", .completed, duration: .seconds(1)))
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
    func compact(instructions: String) async throws {}
    func close() async { sink.finish() }
}

final class ListGate: Sendable {
    private let state = Mutex<(open: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))
    var waiting: Int { state.withLock { $0.waiting.count } }
    func pass() async {
        await withCheckedContinuation { (go: CheckedContinuation<Void, Never>) in
            let now = state.withLock { s -> Bool in
                if s.open { return true }
                s.waiting.append(go)
                return false
            }
            if now { go.resume() }
        }
    }
    func open() {
        let held = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.open = true
            defer { s.waiting = [] }
            return s.waiting
        }
        held.forEach { $0.resume() }
    }
}

@Suite("kore-host, its own History and windows", .serialized, .ownClock)
@MainActor
struct HostArsenalWindowsTests {
    let kit = HostArsenalTests()
    typealias Made = HostArsenalTests.Made

    func data(_ text: String) -> [String: Any] { HostArsenalTests.data(text) }

    @Test func withNoMacABoxChatReopensAHistoryChatAndSendsToIt() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.pastPage = { _, _, _ in nil }
        rig.host.arsenalSaid("drive", hc)
        let me = try kit.caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        let short = AgentRefs.short(target.id)
        target.setTitle("MP")
        rig.host.close(target)
        #expect(rig.host.chat(target.id) == nil && rig.host.fullClients.isEmpty)

        let opened = await kit.ask("kore_open_chat", me, socket: socket, ["session": short, "silent": true])
        #expect(opened.ok && data(opened.text)["message"] as? String == "Opened \u{201C}MP\u{201D}.", "\(opened.text)")
        let back = try #require(rig.host.chat(target.id))
        #expect(back.arsenal == nil && back.isHelper(of: hc.id) && rig.host.boxArsenal.made[hc.id] == [target.id])
        let again = await kit.ask("kore_open_chat", me, socket: socket, ["session": short])
        #expect(again.ok && data(again.text)["message"] as? String == "It was open.", "\(again.text)")

        rig.host.sleep(back)
        rig.host.close(back)
        let sent = await kit.ask("kore_send", me, socket: socket, ["chat": short, "text": "pick up"])
        #expect(sent.ok && data(sent.text)["message"] as? String == "Opened \u{201C}MP\u{201D}. Sent.", "\(sent.text)")
        let woken = try #require(rig.host.chat(target.id))
        try await until { woken.chat?.transcriptView.entries.contains { $0.kind == .user && $0.text.hasSuffix("pick up") } == true }
    }

    @Test func openAndWakeKeepTheCallersMode() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.pastPage = { _, _, _ in nil }
        rig.host.arsenalSaid("own", hc)
        let me = try kit.caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        let short = AgentRefs.short(target.id)
        target.setMode("auto")
        rig.host.close(target)
        let started = made.all.count
        let freer = Chat.freerLine(always: false)
        let open = await kit.ask("kore_open_chat", me, socket: socket, ["session": short])
        #expect(!open.ok && open.text == freer, "\(open.text)")
        let wake = await kit.ask("kore_send", me, socket: socket, ["chat": short, "text": "go"])
        #expect(!wake.ok && wake.text == freer, "\(wake.text)")
        #expect(rig.host.chat(target.id) == nil && made.all.count == started)

        target.setOpener(ArsenalOpener(by: hc.id, turn: nil))
        let helper = await kit.ask("kore_open_chat", me, socket: socket, ["session": short])
        #expect(helper.ok, "\(helper.text)")
        let back = try #require(rig.host.chat(target.id))
        #expect(rig.host.noFreer(back, than: hc), "\(back.record.mode ?? "")")
        #expect((back.modeCeiling ?? .max) <= LinkPolicy.raiseCap.rawValue)
        rig.host.close(back)

        back.setOwner(ChatOwner(host: "grant-mac", gen: 1, since: 0))
        let moved = await kit.ask("kore_open_chat", me, socket: socket, ["session": short])
        #expect(!moved.ok && moved.text == "That chat runs on another device now: open it there.", "\(moved.text)")
        back.setOwner(nil)

        let sub = rig.folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let served = try #require(rig.host.addFolder(sub.path))
        let elsewhere = await kit.ask("kore_open_chat", me, socket: socket, ["session": short, "folder": served])
        #expect(!elsewhere.ok && elsewhere.text == "Past chats can be read only for this chat's own folder: other folders need Workspace.", "\(elsewhere.text)")
    }

    @Test func archivedChatsArePutBackOnlyByWhoOpenedThem() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("own", hc)
        let me = try kit.caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        let short = AgentRefs.short(target.id)
        let archived = await kit.ask("kore_archive", me, socket: socket, ["chat": short])
        #expect(archived.ok && target.record.archived == true, "\(archived.text)")
        let line = HostDaemon.archivedLine(target)
        let open = await kit.ask("kore_open_chat", me, socket: socket, ["session": short])
        #expect(!open.ok && open.text == line, "\(open.text)")
        let wake = await kit.ask("kore_send", me, socket: socket, ["chat": short, "text": "x"])
        #expect(!wake.ok && wake.text == line, "\(wake.text)")
        let theirs = await kit.ask("kore_unarchive", me, socket: socket, ["chat": short])
        #expect(!theirs.ok && theirs.text == "Only you put back a chat this one didn't open (History's Unarchive).", "\(theirs.text)")
        target.setOpener(ArsenalOpener(by: hc.id, turn: nil))
        let mine = await kit.ask("kore_unarchive", me, socket: socket, ["chat": short])
        #expect(mine.ok && target.record.archived != true && rig.host.chat(target.id) == nil, "\(mine.text)")
        let twice = await kit.ask("kore_unarchive", me, socket: socket, ["chat": short])
        #expect(!twice.ok && twice.text == "It isn't archived.", "\(twice.text)")
        let past = await kit.ask("kore_archive", me, socket: socket, ["chat": short])
        #expect(past.ok && target.record.archived == true, "\(past.text)")
    }

    @Test func aForkNeverGivesTheCallerMoreThanItHas() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        var backends: [ForkStandIn] = []
        rig.host.services.backend = { _, _ in
            let backend = ForkStandIn()
            backends.append(backend)
            return backend
        }
        rig.host.arsenalSaid("drive", hc)
        let me = try kit.caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        await hc.chat?.startOnce()
        try await until { hc.chat?.sessionId != nil }
        target.setMode("auto")
        let freer = await kit.ask("kore_fork", me, socket: socket, ["chat": AgentRefs.short(target.id)])
        #expect(!freer.ok && freer.text == Chat.freerLine(always: false), "\(freer.text)")
        let early = await kit.ask("kore_fork", me, socket: socket, ["chat": "."])
        #expect(!early.ok && early.text == "Nothing to fork yet: it hasn't answered.", "\(early.text)")

        let mine = try #require(backends.first)
        mine.sink.yield(.turnStarted("t-1", origin: .user, at: .now))
        mine.sink.yield(.text("a-1", .answer, "an answer"))
        mine.sink.yield(.turnFinished("t-1", .completed, duration: .seconds(1)))
        try await until { hc.chat?.transcriptView.entries.contains { $0.kind == .answer } == true }
        let other = await kit.ask("kore_fork", me, socket: socket, ["chat": ".", "provider": "codex"])
        #expect(!other.ok && other.text == "A box chat can't be forked into another CLI: fork it in Claude.", "\(other.text)")
        let forked = await kit.ask("kore_fork", me, socket: socket, ["chat": ".", "text": "carry on"])
        #expect(forked.ok && data(forked.text)["message"] as? String == "Forked it. Sent.", "\(forked.text)")
        let fork = try #require((data(forked.text)["chat"] as? String).flatMap(rig.host.chat))
        #expect(fork.arsenal == nil && fork.isHelper(of: hc.id) && fork.record.folder == hc.record.folder)
        #expect(rig.host.noFreer(fork, than: hc) && rig.host.boxArsenal.made[hc.id] == [fork.id])
        #expect((fork.modeCeiling ?? .max) <= LinkPolicy.raiseCap.rawValue)
    }

    @Test func aWindowClosesAtDeviceWithNothingLost() async throws {
        let made = Made()
        let (rig, hc, _) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("drive", hc)
        let me = try kit.caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        let sub = rig.folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let served = try #require(rig.host.addFolder(sub.path))
        let far = try #require(rig.host.newChat(folder: served, provider: "claude", modelId: nil))
        let below = await kit.ask("kore_close_window", me, socket: socket, ["window": "sub"])
        #expect(!below.ok && below.text.hasPrefix("A box's window needs Arsenal's"), "\(below.text)")
        rig.host.arsenalSaid("device", until: Int64((Date().timeIntervalSince1970 + 3600) * 1000), hc)
        let own = await kit.ask("kore_close_window", me, socket: socket, ["window": rig.folder.lastPathComponent])
        #expect(!own.ok && own.text == "That's this chat's own window.", "\(own.text)")
        let none = await kit.ask("kore_close_window", me, socket: socket, ["window": "nowhere"])
        #expect(!none.ok && none.text == "No window on \(HostDaemon.boxName) is called nowhere, and Kore on the Mac isn't connected to look there.", "\(none.text)")
        _ = far.setDraft("half a thought")
        let drafted = await kit.ask("kore_close_window", me, socket: socket, ["window": "sub"])
        #expect(!drafted.ok && drafted.text == "\u{201C}\(far.title)\u{201D} in it: Its composer has text not sent.", "\(drafted.text)")
        _ = far.setDraft("")
        let busy = try #require(rig.host.live(far))
        _ = busy.arsenalSend("work", from: "test")
        try await until { far.running }
        let working = await kit.ask("kore_close_window", me, socket: socket, ["window": HostDaemon.shownFolder(served)])
        #expect(!working.ok && working.text.hasSuffix(ArsenalCloseHold.turnLine) && far.running, "\(working.text)")
        try #require(made.all.last).finish("work")
        try await until { !far.running }
        let closed = await kit.ask("kore_close_window", me, socket: socket, ["window": "sub"])
        #expect(closed.ok && data(closed.text)["message"] as? String == "Closed the sub window.", "\(closed.text)")
        #expect(rig.host.chat(far.id) == nil && rig.host.isClosed(served) && rig.host.chat(hc.id) != nil)
    }

    @Test func twoHistoryOpensOfOneSessionMakeOneChat() async throws {
        let made = Made()
        let (rig, _, _) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.pastPage = { _, _, _ in nil }
        let gate = ListGate()
        let listed = [SessionSummary(id: "sess-past-0001", agent: .claude, title: "Old work", updated: Date())]
        rig.host.pastSessions = { provider, _ in
            await gate.pass()
            return provider.id == "claude" ? listed : []
        }
        var said: [LinkMessage.Result] = []
        for id in ["m1", "p1"] {
            let now = rig.host.historyOp(
                .historyOpen, ControlArgs(windowId: HostDaemon.windowID(rig.folder.path), provider: "claude", sessionId: "sess-past-0001"), id: id
            ) { said.append($0) }
            #expect(now == nil)
        }
        try await until { gate.waiting == 2 }
        gate.open()
        try await until { said.count == 2 }
        let on = rig.host.chats.filter { $0.record.session == "sess-past-0001" }
        #expect(on.count == 1 && said.allSatisfy { $0.ok && $0.chatId == on.first?.id }, "\(on.map(\.id)) \(said)")
    }

    @Test func twoArsenalOpensOfOneSessionMakeOneChat() async throws {
        let made = Made()
        let (rig, hc, _) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.pastPage = { _, _, _ in nil }
        let gate = ListGate()
        let listed = [SessionSummary(id: "sess-past-0002", agent: .claude, title: "Old work", updated: Date())]
        rig.host.pastSessions = { provider, _ in
            await gate.pass()
            return provider.id == "claude" ? listed : []
        }
        rig.host.arsenalSaid("drive", hc)
        let summary = HistorySession(id: "sess-past-0002", provider: "claude", title: "Old work", updatedAt: 0, archived: false, open: false)
        async let first = rig.host.openSession(summary, folder: rig.folder.path, under: hc, need: .own)
        async let second = rig.host.openSession(summary, folder: rig.folder.path, under: hc, need: .own)
        try await until { gate.waiting >= 1 }
        for _ in 0..<200 { await Task.yield() }
        #expect(gate.waiting == 1)
        gate.open()
        let (a, b) = await (first, second)
        let on = rig.host.chats.filter { $0.record.session == "sess-past-0002" }
        #expect(on.count == 1, "\(on.map(\.id))")
        guard case .success(let one) = a, case .success(let two) = b else {
            Issue.record("refused")
            return
        }
        #expect(one.hc === on.first && two.hc === on.first && one.opened != two.opened)
        #expect(rig.host.boxArsenal.made[hc.id] == [on.first?.id ?? ""])
    }

    @Test func withAMacLinkedTheBoxStillOwnsItsHistory() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.pastPage = { _, _, _ in nil }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        rig.host.arsenalSaid("drive", hc)
        let me = try kit.caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        func calls() -> [BoxToolCall] {
            client.frames.filter { StreamWire.type($0) == BoxToolCall.type }.compactMap { try? JSONDecoder().decode(BoxToolCall.self, from: $0) }
        }
        let short = AgentRefs.short(target.id)
        rig.host.close(target)
        #expect(await kit.ask("kore_open_chat", me, socket: socket, ["session": short]).ok)
        #expect(await kit.ask("kore_new_chat", me, socket: socket, [:]).ok)
        let archived = await kit.ask("kore_archive", me, socket: socket, ["chat": short])
        #expect(archived.ok && rig.host.chat(target.id) == nil && target.record.archived == true, "\(archived.text)")
        #expect(calls().isEmpty)
        async let shown = kit.ask("kore_show_tab", me, socket: socket, ["chat": "."])
        try await until { calls().count == 1 }
        client.send(BoxToolResult(id: calls()[0].id, ok: true, text: "{}"))
        #expect(await shown.ok)
    }

    @Test func noScreenNoFrontTab() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("drive", hc)
        let me = try kit.caller(rig, hc)
        let said = await kit.ask("kore_show_tab", me, socket: rig.paths.agentSocket.path, ["chat": AgentRefs.short(target.id)])
        #expect(!said.ok && said.text == HostDaemon.notConnected, "\(said.text)")
    }

    @Test func everyCallIsJournaledWithoutWhatItSaid() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        let journal = Journal()
        rig.host.arsenalSaid("drive", hc)
        let me = try kit.caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        let secret = "words-nobody-logs-7731"
        #expect(await kit.ask("kore_send", me, socket: socket, ["chat": AgentRefs.short(target.id), "text": secret]).ok)
        for _ in 0..<3 { _ = await kit.ask("kore_ask", me, socket: socket, ["chat": AgentRefs.short(target.id), "text": secret]) }
        rig.host.arsenalSaid("watch", hc)
        for _ in 0..<3 { _ = await kit.ask("kore_send", me, socket: socket, ["chat": AgentRefs.short(target.id), "text": secret]) }
        let tools = journal.lines.filter { $0.hasPrefix("tool ") && $0.contains(" chat=\(hc.id) ") }
        #expect(tools.allSatisfy { $0.contains("req=r") && $0.contains("tier=") }, "\(tools)")
        #expect(tools.filter { $0.contains("cmd=chat.send") && $0.contains("by=box") && $0.contains("result=ok") }.count == 1, "\(tools)")
        #expect(tools.filter { $0.contains("cmd=chat.ask") && $0.contains("by=none") && $0.contains("result=not_connected") }.count == 1, "\(tools)")
        #expect(tools.filter { $0.contains("cmd=chat.send") && $0.contains("result=tier") }.count == 1, "\(tools)")
        #expect(!journal.lines.contains { $0.contains(secret) })
    }
}
