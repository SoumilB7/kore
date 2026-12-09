import AgentTools
import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// A CLI whose turn runs until it's stopped: a chat that's working, for waits.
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
    /// Ends the turn its last message started, whatever Kore sent with it.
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

/// A box's own Arsenal (the owner, 2026-11-20: "why doesn't kore host have its own arsenal"): a box
/// chat's calls about the box's chats are answered on the box, with the Mac connected or not, by
/// the tier the Mac last said, kept through a restart. What needs the Mac says it isn't connected.
@Suite("kore-host, its own Arsenal", .serialized, .ownClock)
@MainActor
struct HostArsenalTests {
    final class Made {
        var backends: [String: BusyStandIn] = [:]
        var all: [BusyStandIn] = []
    }

    func rig(_ made: Made) throws -> (HostRig, HostChat, HostChat) {
        let rig = try HostRig()
        // Before anything reads the box's accounts: the scratch home, never the real one.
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

    /// One call as `kore-host mcp` makes it, through the agent socket: what the agent reads.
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

        // Renamed, sent to, opened, closed: on the box, as the Mac would, in the same words.
        let renamed = await ask("kore_rename", me, socket: socket, ["to": "Box lead"])
        #expect(renamed.ok && Self.data(renamed.text)["message"] as? String == "Renamed." && hc.title == "Box lead")
        let sent = await ask("kore_send", me, socket: socket, ["chat": short, "text": "hello"])
        #expect(sent.ok && Self.data(sent.text)["message"] as? String == "Sent.", "\(sent.text)")
        try await until { target.running }
        // Its sender, kept by the chat that took it (the tag its row shows), and its report-to (F6).
        #expect(target.chat?.arsenalRecord.messages.last?.sender.name == "Box lead" && target.chat?.arsenalRecord.reportTo == hc.chat?.arsenalSenderKey)
        // A wait holds until the turn ends, and answers with it.
        let backend = try #require(made.all.last)
        async let waited = ask("kore_wait", me, socket: socket, ["chat": short])
        try await until { !rig.host.boxArsenal.waits.isEmpty }
        backend.finish("hello")
        let done = Self.data(await waited.text)
        #expect(done["state"] as? String == "idle" && done["answer"] as? String == "done hello" && done["timedOut"] as? Bool == false, "\(done)")

        let openedText = await ask("kore_new_chat", me, socket: socket, ["text": "start"]).text
        // The answer, then the report of the message sent before (F6: a box chat hears its work end).
        let opened = Self.data(String(openedText.components(separatedBy: AgentTools.reportsBreak).first ?? ""))
        #expect(openedText.contains("Reports: \u{201C}hello\u{201D}"), "\(openedText)")
        let newId = try #require(opened["chat"] as? String, "\(openedText)")
        #expect(opened["message"] as? String == "Opened a Claude chat. Sent." && rig.host.chat(newId)?.record.folder == rig.folder.path)
        #expect(rig.host.chat(newId)?.arsenal == nil)
        // Its turn would hold the close (the stand-in never ends one): its CLI ends first.
        let busy = try #require(rig.host.chat(newId))
        let held = await ask("kore_close", me, socket: socket, ["chat": AgentRefs.short(newId)])
        #expect(!held.ok && held.text == ArsenalCloseHold.turnLine, "\(held.text)")
        rig.host.sleep(busy)
        let closed = await ask("kore_close", me, socket: socket, ["chat": AgentRefs.short(newId)])
        #expect(closed.ok && rig.host.chat(newId) == nil, "\(closed.text)")
        let itself = await ask("kore_close", me, socket: socket, ["chat": "."])
        #expect(!itself.ok && itself.text == "A chat never closes itself.")

        // The box's own History and tabs: answered here (`HostArsenalWindowsTests`).
        // A tab to the front is a screen's: the Mac's, not connected.
        let noScreen = await ask("kore_show_tab", me, socket: socket, ["chat": short])
        #expect(!noScreen.ok && noScreen.text == HostDaemon.notConnected, "\(noScreen.text)")
        let notYet = await ask("kore_fork", me, socket: socket, ["chat": "."])
        #expect(!notYet.ok && notYet.text == "Nothing to fork yet: it hasn't answered.", "\(notYet.text)")
        let noPast = await ask("kore_open_chat", me, socket: socket, ["session": "abc123"])
        #expect(!noPast.ok && noPast.text == "No past chat in \(rig.folder.lastPathComponent) has that id.", "\(noPast.text)")

        // What only the Mac has: said cleanly, nothing else tried.
        for (tool, args) in [
            ("kore_new_chat", ["place": "mac"]),
            ("kore_ask", ["chat": short, "text": "q"]), ("kore_reply", ["ask": "a1", "text": "x"]), ("kore_fetch", ["path": "mac:/tmp/x"]),
            ("kore_wait", ["ask": "a1"]),
        ] as [(String, [String: String])] {
            let said = await ask(tool, me, socket: socket, args)
            #expect(!said.ok && said.text == HostDaemon.notConnected, "\(tool): \(said.text)")
        }
        // A chat no box chat is: no such chat here, and the Mac wasn't there to look (T17).
        let unknown = await ask("kore_read_chat", me, socket: socket, ["chat": "deadbeef"])
        #expect(!unknown.ok && unknown.text.hasPrefix("No chat on \(HostDaemon.boxName) matches"), "\(unknown.text)")
    }

    /// With no Mac connected, the box archives its own open chats by the same rules: Window
    /// archives any chat in its box window (the user's too, and itself once its turn ends) and none
    /// in another, which is Workspace's. A past chat's, and putting one back: its History's here too.
    /// The owner, 2026-12-09: a box chat ("Slack") sent work to another and never heard it end.
    /// Its report goes to the sender as it is now: its CLI stopped and started again (a new
    /// `Chat`), and the box's map of the ids its chats had gone (a relaunch), by its box id.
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
    }

    /// A report for a box chat whose Arsenal is off waits with it (no wake) and goes once it's on
    /// again; one for a box chat closed since it sent waits in its record for it to open again.
    @Test func aReportWaitsForItsSenderToComeBack() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        // Records kept on disk, as `kore-host run` keeps them (process-wide: put back after).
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

        // Its Arsenal off as the work ends: kept, its dot, no wake.
        rig.host.arsenalSaid(nil, hc)
        working.finish("one")
        try await wait("held") { hc.chat?.arsenalReportsHeld == true }
        #expect(hc.chat?.pendingReports.count == 1)
        // Said to its clients (their tabs' dot), and read back as it was said.
        let said = HostMeta.meta(hc)
        #expect(said.reportsHeld == 1)
        #expect(try JSONDecoder().decode(ChatMeta.self, from: JSONEncoder().encode(said)).reportsHeld == 1)
        // On again: it goes (its wake starts its CLI).
        rig.host.arsenalSaid("drive", hc)
        try await wait("released") { hc.chat?.pendingReports.isEmpty == true && hc.chat?.arsenalReportsHeld == false }
        #expect(HostMeta.meta(hc).reportsHeld == nil)

        // Closed since it sent: kept under its session for when it opens again.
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
        // Window on a box: the box window (folder) the chat is in. Another's chat: Workspace's.
        let sub = rig.folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let served = try #require(rig.host.addFolder(sub.path))
        let far = try #require(rig.host.newChat(folder: served, provider: "claude", modelId: nil))
        // Arsenal on, so the caller sees it (a chat off in another folder isn't there to it).
        rig.host.arsenalSaid("watch", far)
        for tool in ["kore_archive", "kore_stop", "kore_compact"] {
            let elsewhere = await ask(tool, me, socket: socket, ["chat": AgentRefs.short(far.id)])
            #expect(!elsewhere.ok && elsewhere.text == AgentTools.otherWindowLine(has: "own"), "\(tool): \(elsewhere.text)")
        }
        // In its own: the user's chat beside it too.
        let theirs = await ask("kore_archive", me, socket: socket, ["chat": AgentRefs.short(target.id)])
        #expect(theirs.ok && target.record.archived == true, "\(theirs.text)")
        let past = await ask("kore_unarchive", me, socket: socket, ["chat": "abc12345"])
        #expect(!past.ok && past.text == "No chat in \(rig.folder.lastPathComponent) has the id \u{201C}abc12345\u{201D}.", "\(past.text)")

        // Two helpers it opens (Workspace), then archived at Window.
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
        // The other archives itself: once its turn ends.
        rig.host.arsenalSaid("own", helpers[1])
        let second = try caller(rig, helpers[1])
        let later = await ask("kore_archive", second, socket: socket, ["chat": "."])
        #expect(later.ok && Self.data(later.text)["message"] as? String == Chat.archiveAtEndLine && rig.host.chat(helpers[1].id) != nil, "\(later.text)")
        made.all[made.all.count - 1].finish("two")
        try await until { rig.host.chat(helpers[1].id) == nil }
        #expect(helpers[1].record.archived == true)
    }

    /// With no Mac, the box's own new chats and sends put the helper's ground rule in front of a
    /// message to a chat this one opened, and never in front of one to a chat it didn't. No
    /// argument leaves it out.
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
        // Its helper record says who reads it (`ArsenalHelpers`), however it came to be kept (a
        // Mac's `setOpener` here): this chat's helper reads the rule; taken over, nobody's.
        // (Each its own chat: a stand-in's turn never ends, so a second message would wait; and
        // room for each one's CLI beside the busy three.)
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

    /// The box answers kore_set_compact itself: the live chat's point and the record kept for
    /// its next start.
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
        // Never given one: off, in the Mac's words.
        let off = await ask("kore_list_chats", me, socket: socket)
        #expect(!off.ok && off.text == AgentTools.offLine(box: true))
        // Read: reads here; Drive's tools refused for the tier, as on the Mac.
        rig.host.arsenalSaid("watch", hc)
        #expect(await ask("kore_list_chats", me, socket: socket).ok)
        let send = await ask("kore_send", me, socket: socket, ["chat": AgentRefs.short(target.id), "text": "x"])
        #expect(!send.ok && send.text == AgentTools.tierLine("chat.send", has: "watch"))
        let rename = await ask("kore_rename", me, socket: socket, ["to": "x"])
        #expect(!rename.ok && rename.text == AgentTools.tierLine("chat.rename", has: "watch"))

        // Kept in the chat's record: back after kore-host restarts, and so are its answers.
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
        // Turned off: kept off.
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
        // A wait per caller and chat: the next on the same chat is refused as the Mac refuses it.
        async let first = ask("kore_wait", me, socket: socket, ["chat": short, "timeout": 300])
        try await until { rig.host.boxArsenal.waits.count == 1 }
        let twice = await ask("kore_wait", me, socket: socket, ["chat": short])
        #expect(!twice.ok && twice.text == "Already waiting on that chat.")
        // Calls in flight: three more fill the chat's places (a wait each on other chats), the fifth is turned away.
        rig.host.boxArsenal.inFlight[hc.id, default: 0] += 3
        let fifth = await ask("kore_caps", me, socket: socket)
        #expect(!fifth.ok && fifth.text == AgentTools.tooManyLine)
        rig.host.boxArsenal.inFlight[hc.id, default: 0] -= 3
        try #require(made.all.last).finish("busy")
        #expect(await first.ok)
        #expect(await ask("kore_caps", me, socket: socket).ok)
    }

    /// With a Mac connected, the box's own chats are still answered here; what reads both devices
    /// goes to the Mac; and a chat the Mac has no tab for is answered here when the Mac says so.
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
        // The list is the Mac's (its chats too); with no tab of this chat there, the box answers.
        async let listed = ask("kore_list_chats", me, socket: socket)
        try await until { calls().count == 1 }
        client.send(BoxToolResult(id: calls()[0].id, ok: false, code: "no_chat", text: HostDaemon.noTabLine))
        let list = await listed
        #expect(list.ok && list.text.contains(target.id), "\(list.text)")
    }
}
