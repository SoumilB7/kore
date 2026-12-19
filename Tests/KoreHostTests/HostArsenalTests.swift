import AgentTools
import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@MainActor
final class BusyStandIn: ChatBackend {
    let events: AsyncStream<ChatEvent>
    let sink: AsyncStream<ChatEvent>.Continuation
    var sessionId: String? { nil }
    init() { (events, sink) = AsyncStream.makeStream() }
    func start() async throws {}
    func noteNextTurn(_ note: String) {}
    private(set) var lastTurn: String?
    func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
        lastTurn = "t-\(text)"
        sink.yield(.turnStarted("t-\(text)", origin: .user, at: .now))
        return true
    }
    func finishLast(_ answer: String) {
        sink.yield(.text("b-\(answer)", .answer, "done \(answer)"))
        sink.yield(.turnFinished(lastTurn ?? "t-\(answer)", .completed, duration: .seconds(1)))
    }
    func finish(_ text: String) {
        sink.yield(.text("b-\(text)", .answer, "done \(text)"))
        sink.yield(.turnFinished("t-\(text)", .completed, duration: .seconds(1)))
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

@Suite("kore-host, its own Arsenal", .serialized, .ownClock)
@MainActor
struct HostArsenalTests {
    final class Made {
        var backends: [String: BusyStandIn] = [:]
        var all: [BusyStandIn] = []
    }

    func rig(_ made: Made) throws -> (HostRig, HostChat, HostChat) {
        let rig = try HostRig()
        rig.host.sessionEnv["HOME"] = rig.root.path
        try rig.host.start()
        rig.host.services.backend = { _, _ in
            let backend = BusyStandIn()
            made.all.append(backend)
            return backend
        }
        let caller = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let target = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        return (rig, caller, target)
    }

    nonisolated func ask(_ tool: String, _ hc: (id: String, pass: String), socket: String, _ args: [String: Any] = [:]) async -> (ok: Bool, text: String) {
        let box = UncheckedArgs(args)
        return await Task.detached {
            let env = ["KORE_AGENT_SOCKET": socket, KoreReach.chatVariable: hc.id, "KORE_AGENT_PASS": hc.pass]
            let result = HostToolServer.call(tool, box.args, env)
            let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            return (result["isError"] as? Bool == false, text)
        }.value
    }

    struct UncheckedArgs: @unchecked Sendable {
        let args: [String: Any]
        init(_ args: [String: Any]) { self.args = args }
    }

    func caller(_ rig: HostRig, _ hc: HostChat) throws -> (id: String, pass: String) {
        let chat = try #require(rig.host.live(hc))
        return (hc.id, chat.agentPass)
    }

    static func data(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    @Test func everyBoxLocalToolWorksWithTheLinkDown() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        #expect(rig.host.fullClients.isEmpty)
        rig.host.arsenalSaid("drive", hc)
        let me = try caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        let short = AgentRefs.short(target.id)

        let whoami = Self.data(await ask("kore_whoami", me, socket: socket).text)
        #expect((whoami["caller"] as? [String: Any])?["chat"] as? String == hc.id && whoami["tier"] as? String == "drive")
        let caps = await ask("kore_caps", me, socket: socket)
        #expect(caps.ok && caps.text.contains("chat.send"))
        let list = Self.data(await ask("kore_list_chats", me, socket: socket).text)["chats"] as? [[String: Any]] ?? []
        #expect(Set(list.compactMap { $0["id"] as? String }) == [hc.id, target.id])
        #expect(list.first { $0["id"] as? String == hc.id }?["own"] as? Bool == true)
        #expect(list.allSatisfy { ($0["folder"] as? String)?.hasPrefix(HostDaemon.boxName + ":") == true })
        for (tool, args, keys) in [
            ("kore_show_chat", ["chat": short], ["chat", "pending", "rows"]), ("kore_read_chat", ["chat": short], ["chat", "more", "rows"]),
            ("kore_pending", [:], ["cards"]), ("kore_pending", ["chat": short], ["cards"]), ("kore_history", [:], ["folder", "more", "sessions"]),
            ("kore_history", ["folder": rig.folder.path], ["folder", "more", "sessions"]), ("kore_options", [:], ["chat", "mode", "models", "modes"]),
            ("kore_wait", ["chat": short], ["cards", "chat", "state", "timedOut"]), ("kore_stop", ["chat": short], ["chat", "message"]),
        ] as [(String, [String: String], [String])] {
            let said = await ask(tool, me, socket: socket, args)
            #expect(said.ok && Set(keys).isSubset(of: Self.data(said.text).keys), "\(tool) \(args): \(said.text)")
        }

        let renamed = await ask("kore_rename", me, socket: socket, ["to": "Box lead"])
        #expect(renamed.ok && Self.data(renamed.text)["message"] as? String == "Renamed." && hc.title == "Box lead")
        let sent = await ask("kore_send", me, socket: socket, ["chat": short, "text": "hello"])
        #expect(sent.ok && Self.data(sent.text)["message"] as? String == "Sent.", "\(sent.text)")
        try await until { target.running }
        #expect(target.chat?.arsenalRecord.messages.last?.sender.name == "Box lead" && target.chat?.arsenalRecord.reportTo == hc.chat?.arsenalSenderKey)
        let backend = try #require(made.all.last)
        async let waited = ask("kore_wait", me, socket: socket, ["chat": short])
        try await until { !rig.host.boxArsenal.waits.isEmpty }
        backend.finish("hello")
        let done = Self.data(await waited.text)
        #expect(done["state"] as? String == "idle" && done["answer"] as? String == "done hello" && done["timedOut"] as? Bool == false, "\(done)")

        let openedText = await ask("kore_new_chat", me, socket: socket, ["text": "start"]).text
        let opened = Self.data(String(openedText.components(separatedBy: AgentTools.reportsBreak).first ?? ""))
        #expect(openedText.contains("Reports: \u{201C}hello\u{201D}"), "\(openedText)")
        let newId = try #require(opened["chat"] as? String, "\(openedText)")
        #expect(opened["message"] as? String == "Opened a Claude chat. Sent." && rig.host.chat(newId)?.record.folder == rig.folder.path)
        #expect(rig.host.chat(newId)?.arsenal == nil)
        let busy = try #require(rig.host.chat(newId))
        let held = await ask("kore_close", me, socket: socket, ["chat": AgentRefs.short(newId)])
        #expect(!held.ok && held.text == ArsenalCloseHold.turnLine, "\(held.text)")
        rig.host.sleep(busy)
        let closed = await ask("kore_close", me, socket: socket, ["chat": AgentRefs.short(newId)])
        #expect(closed.ok && rig.host.chat(newId) == nil, "\(closed.text)")
        let itself = await ask("kore_close", me, socket: socket, ["chat": "."])
        #expect(!itself.ok && itself.text == "A chat never closes itself.")

        let noScreen = await ask("kore_show_tab", me, socket: socket, ["chat": short])
        #expect(!noScreen.ok && noScreen.text == HostDaemon.notConnected, "\(noScreen.text)")
        let notYet = await ask("kore_fork", me, socket: socket, ["chat": "."])
        #expect(!notYet.ok && notYet.text == "Nothing to fork yet: it hasn't answered.", "\(notYet.text)")
        let noPast = await ask("kore_open_chat", me, socket: socket, ["session": "abc123"])
        #expect(!noPast.ok && noPast.text == "No past chat in \(rig.folder.lastPathComponent) has that id.", "\(noPast.text)")

        for (tool, args) in [
            ("kore_new_chat", ["place": "mac"]),
            ("kore_ask", ["chat": short, "text": "q"]), ("kore_reply", ["ask": "a1", "text": "x"]), ("kore_fetch", ["path": "mac:/tmp/x"]),
            ("kore_wait", ["ask": "a1"]),
        ] as [(String, [String: String])] {
            let said = await ask(tool, me, socket: socket, args)
            #expect(!said.ok && said.text == HostDaemon.notConnected, "\(tool): \(said.text)")
        }
        let unknown = await ask("kore_read_chat", me, socket: socket, ["chat": "deadbeef"])
        #expect(!unknown.ok && unknown.text.hasPrefix("No chat on \(HostDaemon.boxName) matches"), "\(unknown.text)")
    }

    @Test func aReportReachesItsSenderAfterItsChatWasMadeAgain() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("drive", hc)
        let me = try caller(rig, hc)
        let sent = await ask("kore_send", me, socket: rig.paths.agentSocket.path, ["chat": AgentRefs.short(target.id), "text": "hello"])
        #expect(sent.ok, "\(sent.text)")
        try await until { target.running }
        #expect(target.chat?.arsenalRecord.reportTo == hc.id)
        let working = try #require(made.all.last)

        let before = try #require(hc.chat?.id)
        rig.host.sleep(hc)
        rig.host.boxArsenal.chatIds = [:]
        let now = try #require(rig.host.live(hc))
        #expect(now.id != before && hc.chat?.pendingReports.isEmpty == true)
        working.finish("hello")
        try await until { hc.chat?.pendingReports.isEmpty == false }
        #expect(hc.chat?.pendingReports.first?.kind == .report)
        let short = try #require(hc.chat?.pendingReports.first?.short)
        #expect(short == AgentRefs.short(target.id))
        let again = try caller(rig, hc)
        let read = await ask("kore_read_chat", again, socket: rig.paths.agentSocket.path, ["chat": short])
        #expect(read.ok, "\(read.text)")
    }

    @Test func aReportWaitsForItsSenderToComeBack() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        let keptRoot = ArsenalRecords.root.value
        HostDaemon.keepSenders(rig.paths)
        defer {
            ArsenalRecords.root.value = keptRoot
            rig.finish()
        }
        func wait(_ what: String, _ check: () -> Bool) async throws {
            do { try await until(check) } catch {
                Issue.record("waited for: \(what)")
                throw error
            }
        }
        rig.host.arsenalSaid("drive", hc)
        let me = try caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        #expect(await ask("kore_send", me, socket: socket, ["chat": AgentRefs.short(target.id), "text": "one"]).ok)
        try await wait("target running") { target.running }
        let working = try #require(made.all.last)

        rig.host.arsenalSaid(nil, hc)
        working.finish("one")
        try await wait("held") { hc.chat?.arsenalReportsHeld == true }
        #expect(hc.chat?.pendingReports.count == 1)
        let said = HostMeta.meta(hc)
        #expect(said.reportsHeld == 1)
        #expect(try JSONDecoder().decode(ChatMeta.self, from: JSONEncoder().encode(said)).reportsHeld == 1)
        rig.host.arsenalSaid("drive", hc)
        try await wait("released") { hc.chat?.pendingReports.isEmpty == true && hc.chat?.arsenalReportsHeld == false }
        #expect(HostMeta.meta(hc).reportsHeld == nil)

        try await wait("caller CLI") { made.all.count >= 2 }
        try #require(made.all.last).sink.yield(.sessionIdentified("s-lead"))
        try await wait("session kept") { hc.record.session == "s-lead" }
        #expect(await ask("kore_send", me, socket: socket, ["chat": AgentRefs.short(target.id), "text": "two"]).ok)
        try await wait("sent again") { target.chat?.arsenalRecord.reportTo == hc.id && target.running }
        rig.host.close(hc)
        working.finishLast("two")
        try await wait("kept in its record") { ArsenalRecords.read("s-lead")?.pending.isEmpty == false }
        #expect(ArsenalRecords.read("s-lead")?.pending.first?.kind == .report)
    }

    @Test func archiveWithTheLinkDownFollowsTheTiers() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("own", hc)
        let me = try caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        let sub = rig.folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let served = try #require(rig.host.addFolder(sub.path))
        let far = try #require(rig.host.newChat(folder: served, provider: "claude", modelId: nil))
        rig.host.arsenalSaid("watch", far)
        for tool in ["kore_archive", "kore_stop", "kore_compact"] {
            let elsewhere = await ask(tool, me, socket: socket, ["chat": AgentRefs.short(far.id)])
            #expect(!elsewhere.ok && elsewhere.text == AgentTools.otherWindowLine(has: "own"), "\(tool): \(elsewhere.text)")
        }
        let theirs = await ask("kore_archive", me, socket: socket, ["chat": AgentRefs.short(target.id)])
        #expect(theirs.ok && target.record.archived == true, "\(theirs.text)")
        let past = await ask("kore_unarchive", me, socket: socket, ["chat": "abc12345"])
        #expect(!past.ok && past.text == "No chat in \(rig.folder.lastPathComponent) has the id \u{201C}abc12345\u{201D}.", "\(past.text)")

        rig.host.arsenalSaid("drive", hc)
        var helpers: [HostChat] = []
        for text in ["one", "two"] {
            let opened = Self.data(await ask("kore_new_chat", me, socket: socket, ["text": text]).text)
            helpers.append(try #require((opened["chat"] as? String).flatMap { rig.host.chat($0) }))
        }
        rig.host.arsenalSaid("own", hc)
        let busy = await ask("kore_archive", me, socket: socket, ["chat": AgentRefs.short(helpers[0].id)])
        #expect(!busy.ok && busy.text == ArsenalCloseHold.turnLine, "\(busy.text)")
        made.all[made.all.count - 2].finish("one")
        try await until { !helpers[0].running }
        let archived = await ask("kore_archive", me, socket: socket, ["chat": AgentRefs.short(helpers[0].id)])
        #expect(archived.ok && rig.host.chat(helpers[0].id) == nil && helpers[0].record.archived == true, "\(archived.text)")
        rig.host.arsenalSaid("own", helpers[1])
        let second = try caller(rig, helpers[1])
        let later = await ask("kore_archive", second, socket: socket, ["chat": "."])
        #expect(later.ok && Self.data(later.text)["message"] as? String == Chat.archiveAtEndLine && rig.host.chat(helpers[1].id) != nil, "\(later.text)")
        made.all[made.all.count - 1].finish("two")
        try await until { rig.host.chat(helpers[1].id) == nil }
        #expect(helpers[1].record.archived == true)
    }

    @Test func aBoxChatsHelperReadsTheGroundRule() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("drive", hc)
        let me = try caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        func users(_ chat: HostChat) -> [String] { chat.chat?.transcriptView.entries.filter { $0.kind == .user }.map(\.text) ?? [] }
        let opened = Self.data(await ask("kore_new_chat", me, socket: socket, ["text": "tidy up"]).text)
        let helper = try #require((opened["chat"] as? String).flatMap { rig.host.chat($0) })
        try await until { !users(helper).isEmpty }
        #expect(users(helper) == [HelperRule.line + "\n\ntidy up"], "\(users(helper))")
        let sent = await ask("kore_send", me, socket: socket, ["chat": AgentRefs.short(target.id), "text": "hello"])
        #expect(sent.ok, "\(sent.text)")
        try await until { !users(target).isEmpty }
        #expect(users(target) == ["hello"], "\(users(target))")
        rig.host.maxRunning = 6
        let kept = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        kept.setOpener(ArsenalOpener(by: hc.id, turn: nil))
        #expect(kept.isHelper && kept.isHelper(of: hc.id) && !kept.isHelper(of: "another"))
        #expect(await ask("kore_send", me, socket: socket, ["chat": AgentRefs.short(kept.id), "text": "again"]).ok)
        try await until { !users(kept).isEmpty }
        #expect(users(kept) == [HelperRule.line + "\n\nagain"] && kept.chat?.isHelper == true, "\(users(kept))")
        let taken = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        taken.setOpener(ArsenalOpener(by: hc.id, turn: nil))
        taken.setOpener(nil)
        #expect(!taken.isHelper)
        #expect(await ask("kore_send", me, socket: socket, ["chat": AgentRefs.short(taken.id), "text": "mine now"]).ok)
        try await until { !users(taken).isEmpty }
        #expect(users(taken) == ["mine now"] && taken.chat?.isHelper == false, "\(users(taken))")
        let asked = Self.data(await ask("kore_new_chat", me, socket: socket, ["text": "as is", "rules": false]).text)
        let second = try #require((asked["chat"] as? String).flatMap { rig.host.chat($0) })
        try await until { !users(second).isEmpty }
        #expect(users(second) == [HelperRule.line + "\n\nas is"], "\(users(second))")
    }

    @Test func setCompactIsKeptInTheBoxsRecord() async throws {
        let made = Made()
        let (rig, hc, _) = try rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("own", hc)
        let me = try caller(rig, hc)
        let said = await ask("kore_set_compact", me, socket: rig.paths.agentSocket.path, ["point": 60])
        #expect(said.ok && Self.data(said.text)["message"] as? String == "Auto-compact at 60%.", "\(said.text)")
        #expect(hc.record.autoCompact == 60 && hc.chat?.context.autoCompactAt == 60)
        let off = await ask("kore_set_compact", me, socket: rig.paths.agentSocket.path, ["point": "off"])
        #expect(off.ok && hc.record.autoCompact == 0 && hc.chat?.context.autoCompactAt == nil, "\(off.text)")
    }

    @Test func theTierIsTheBoxsOwnRulesAndSurvivesARestart() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        let socket = rig.paths.agentSocket.path
        var me = try caller(rig, hc)
        let off = await ask("kore_list_chats", me, socket: socket)
        #expect(!off.ok && off.text == AgentTools.offLine(box: true))
        rig.host.arsenalSaid("watch", hc)
        #expect(await ask("kore_list_chats", me, socket: socket).ok)
        let send = await ask("kore_send", me, socket: socket, ["chat": AgentRefs.short(target.id), "text": "x"])
        #expect(!send.ok && send.text == AgentTools.tierLine("chat.send", has: "watch"))
        let rename = await ask("kore_rename", me, socket: socket, ["to": "x"])
        #expect(!rename.ok && rename.text == AgentTools.tierLine("chat.rename", has: "watch"))

        rig.host.arsenalSaid("drive", hc)
        let id = hc.id
        rig.restart()
        rig.host.sessionEnv["HOME"] = rig.root.path
        try rig.host.start()
        rig.host.services.backend = { _, _ in BusyStandIn() }
        let again = try #require(rig.host.chat(id))
        #expect(again.arsenal == "drive")
        me = try caller(rig, again)
        let caps = Self.data(await ask("kore_caps", me, socket: socket).text)
        #expect(caps["tier"] as? String == "drive")
        rig.host.arsenalSaid(nil, again)
        rig.restart()
        #expect(rig.host.chat(id)?.arsenal == nil)
    }

    @Test func aChatHoldsFourCallsAtOnceOnTheBox() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("drive", hc)
        let me = try caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        let short = AgentRefs.short(target.id)
        #expect(await ask("kore_send", me, socket: socket, ["chat": short, "text": "busy"]).ok)
        try await until { target.running }
        async let first = ask("kore_wait", me, socket: socket, ["chat": short, "timeout": 300])
        try await until { rig.host.boxArsenal.waits.count == 1 }
        let twice = await ask("kore_wait", me, socket: socket, ["chat": short])
        #expect(!twice.ok && twice.text == "Already waiting on that chat.")
        rig.host.boxArsenal.inFlight[hc.id, default: 0] += 3
        let fifth = await ask("kore_caps", me, socket: socket)
        #expect(!fifth.ok && fifth.text == AgentTools.tooManyLine)
        rig.host.boxArsenal.inFlight[hc.id, default: 0] -= 3
        try #require(made.all.last).finish("busy")
        #expect(await first.ok)
        #expect(await ask("kore_caps", me, socket: socket).ok)
    }

    @Test func withTheMacConnectedTheBoxAnswersItsOwnChats() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        rig.host.arsenalSaid("drive", hc)
        let me = try caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        func calls() -> [BoxToolCall] {
            client.frames.filter { StreamWire.type($0) == BoxToolCall.type }.compactMap { try? JSONDecoder().decode(BoxToolCall.self, from: $0) }
        }
        let read = await ask("kore_read_chat", me, socket: socket, ["chat": AgentRefs.short(target.id)])
        #expect(read.ok && calls().isEmpty)
        async let listed = ask("kore_list_chats", me, socket: socket)
        try await until { calls().count == 1 }
        client.send(BoxToolResult(id: calls()[0].id, ok: false, code: "no_chat", text: HostDaemon.noTabLine))
        let list = await listed
        #expect(list.ok && list.text.contains(target.id), "\(list.text)")
    }
}
