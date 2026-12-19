import AgentTools
import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("kore-host, Step 1 judged as it acts, one writer", .serialized, .ownClock)
@MainActor
struct HostArsenalCommitTests {
    let kit = HostArsenalTests()
    typealias Made = HostArsenalTests.Made

    func data(_ text: String) -> [String: Any] { HostArsenalTests.data(text) }

    static func soon() -> Int64 { Int64((Date().timeIntervalSince1970 + 3600) * 1000) }

    func gated(_ rig: HostRig, _ ids: [String], gates: [ListGate]) {
        rig.host.pastPage = { _, _, _ in nil }
        let listed = ids.map { SessionSummary(id: $0, agent: .claude, title: "Old \($0)", updated: Date()) }
        var asked = 0
        rig.host.pastSessions = { provider, _ in
            let gate = await MainActor.run { () -> ListGate in
                defer { asked += 1 }
                return gates[min(asked, gates.count - 1)]
            }
            await gate.pass()
            return provider.id == "claude" ? listed : []
        }
    }

    func summary(_ id: String) -> HistorySession {
        HistorySession(id: id, provider: "claude", title: "Old \(id)", updatedAt: 0, archived: false, open: false)
    }

    func records(_ rig: HostRig, session: String) -> [HostChat] {
        (rig.host.chats + rig.host.closedChats).filter { $0.record.session == session || $0.id == session }
    }

    @Test func whatChangesDuringTheWaitIsJudgedAtTheOpen() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        let first = ListGate()
        gated(rig, ["sess-a", "sess-b"], gates: [first])
        rig.host.arsenalSaid("drive", hc)

        async let lowered = rig.host.openSession(summary("sess-a"), folder: rig.folder.path, under: hc, need: .own)
        try await until { first.waiting == 1 }
        rig.host.arsenalSaid(nil, hc)
        first.open()
        guard case .failure(let refused) = await lowered else { Issue.record("opened after the caller lost its tier"); return }
        #expect(data(String(decoding: refused.line, as: UTF8.self))["code"] as? String == "tier")
        #expect(records(rig, session: "sess-a").isEmpty && rig.host.boxArsenal.made[hc.id] == nil)

        let second = ListGate()
        gated(rig, ["sess-a", "sess-b"], gates: [second])
        rig.host.arsenalSaid("drive", hc)
        async let archived = rig.host.openSession(summary("sess-b"), folder: rig.folder.path, under: hc, need: .own)
        try await until { second.waiting == 1 }
        _ = rig.host.historyOp(.historyArchive, ControlArgs(on: true, sessionId: "sess-b"), id: "a1") { _ in }
        second.open()
        guard case .failure(let archivedLine) = await archived else { Issue.record("opened an archived chat"); return }
        #expect(String(decoding: archivedLine.line, as: UTF8.self).contains("It's archived"))
        #expect(records(rig, session: "sess-b").isEmpty)

        let third = ListGate()
        gated(rig, ["sess-a"], gates: [third])
        rig.host.arsenalSaid("own", hc)
        rig.host.close(target)
        let me = try kit.caller(rig, hc)
        async let archive = kit.ask("kore_archive", me, socket: rig.paths.agentSocket.path, ["chat": AgentRefs.short(target.id)])
        try await until { third.waiting >= 1 }
        _ = rig.host.reopen(target.id)
        third.open()
        let said = await archive
        #expect(!said.ok && said.text == "It's open: name it by its tab's id (kore_list_chats).", "\(said.text)")
        #expect(rig.host.chat(target.id) != nil && target.record.archived != true)

        let fourth = ListGate()
        gated(rig, ["sess-c"], gates: [fourth])
        async let gone = rig.host.openSession(summary("sess-c"), folder: rig.folder.path, under: hc, need: .own)
        try await until { fourth.waiting == 1 }
        rig.host.close(hc)
        fourth.open()
        guard case .failure = await gone else { Issue.record("opened for a closed caller"); return }
        #expect(records(rig, session: "sess-c").isEmpty)
    }

    @Test func concurrentOpensCantPassOneBudget() async throws {
        let made = Made()
        let (rig, hc, _) = try kit.rig(made)
        defer { rig.finish() }
        let gate = ListGate()
        gated(rig, ["sess-x", "sess-y"], gates: [gate])
        rig.host.arsenalSaid("drive", hc)
        for _ in 0..<(ArsenalRules.madeOpen - 1) {
            let helper = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
            rig.host.boxArsenal.made[hc.id, default: []].append(helper.id)
        }
        async let x = rig.host.openSession(summary("sess-x"), folder: rig.folder.path, under: hc, need: .own)
        async let y = rig.host.openSession(summary("sess-y"), folder: rig.folder.path, under: hc, need: .own)
        try await until { gate.waiting == 2 }
        gate.open()
        let outcomes = await [x, y]
        let opened = outcomes.filter { if case .success = $0 { true } else { false } }
        #expect(opened.count == 1 && rig.host.boxArsenal.made[hc.id]?.count == ArsenalRules.madeOpen)
    }

    @Test func aViewerAndAnAgentOpeningOneSessionMakeOneChat() async throws {
        let made = Made()
        let (rig, hc, _) = try kit.rig(made)
        defer { rig.finish() }
        let (a, b) = (ListGate(), ListGate())
        gated(rig, ["sess-m"], gates: [a, b])
        rig.host.arsenalSaid("drive", hc)
        var said: LinkMessage.Result?
        let window = HostDaemon.windowID(rig.folder.path)
        #expect(rig.host.historyOp(.historyOpen, ControlArgs(windowId: window, provider: "claude", sessionId: "sess-m"), id: "m1") { said = $0 } == nil)
        try await until { a.waiting == 1 }
        async let agent = rig.host.openSession(summary("sess-m"), folder: rig.folder.path, under: hc, need: .own)
        try await until { b.waiting == 1 }
        a.open()
        try await until { said != nil }
        b.open()
        guard case .success(let mine) = await agent else { Issue.record("refused"); return }
        let on = records(rig, session: "sess-m")
        #expect(on.count == 1 && said?.chatId == on.first?.id && mine.hc === on.first)
        #expect(!mine.opened && !mine.hc.isHelper(of: hc.id) && rig.host.boxArsenal.made[hc.id] == nil, "\(String(describing: mine.hc.record.opener))")
    }

    @Test func theWinnerClosingOrArchivingBeforeTheOtherResumesMakesNoSecondChat() async throws {
        let made = Made()
        let (rig, hc, _) = try kit.rig(made)
        defer { rig.finish() }
        let (a, b) = (ListGate(), ListGate())
        gated(rig, ["sess-n"], gates: [a, b])
        rig.host.arsenalSaid("drive", hc)
        var said: LinkMessage.Result?
        let window = HostDaemon.windowID(rig.folder.path)
        _ = rig.host.historyOp(.historyOpen, ControlArgs(windowId: window, provider: "claude", sessionId: "sess-n"), id: "m1") { said = $0 }
        try await until { a.waiting == 1 }
        async let agent = rig.host.openSession(summary("sess-n"), folder: rig.folder.path, under: hc, need: .own)
        try await until { b.waiting == 1 }
        a.open()
        try await until { said != nil }
        let first = try #require(said?.chatId.flatMap(rig.host.chat))
        rig.host.close(first)
        b.open()
        guard case .success(let back) = await agent else { Issue.record("refused"); return }
        #expect(records(rig, session: "sess-n").count == 1 && back.hc === first && back.opened && first.isHelper(of: hc.id))

        let (c, d) = (ListGate(), ListGate())
        gated(rig, ["sess-o"], gates: [c, d])
        said = nil
        _ = rig.host.historyOp(.historyOpen, ControlArgs(windowId: window, provider: "claude", sessionId: "sess-o"), id: "m2") { said = $0 }
        try await until { c.waiting == 1 }
        async let late = rig.host.openSession(summary("sess-o"), folder: rig.folder.path, under: hc, need: .own)
        try await until { d.waiting == 1 }
        c.open()
        try await until { said != nil }
        let other = try #require(said?.chatId.flatMap(rig.host.chat))
        rig.host.close(other)
        other.setArchived(true)
        d.open()
        guard case .failure = await late else { Issue.record("opened an archived chat"); return }
        #expect(records(rig, session: "sess-o").count == 1 && rig.host.chat(other.id) == nil)

        other.setArchived(false)
        other.setOwner(ChatOwner(host: "grant-mac", gen: 1, since: 0))
        guard case .failure = await rig.host.openSession(summary("sess-o"), folder: rig.folder.path, under: hc, need: .own) else {
            Issue.record("opened a moved chat"); return
        }
    }

    @Test func aRefusedWakeLeavesNothingOpen() async throws {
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
        let freer = await kit.ask("kore_send", me, socket: socket, ["chat": short, "text": "go"])
        #expect(!freer.ok && rig.host.chat(target.id) == nil && made.all.count == started, "\(freer.text)")

        target.setOpener(ArsenalOpener(by: hc.id, turn: nil))
        rig.host.maxRunning = 1
        _ = hc.chat?.arsenalSend("keep busy", from: "test")
        try await until { hc.running }
        let full = await kit.ask("kore_send", me, socket: socket, ["chat": short, "text": "go"])
        #expect(!full.ok && full.text == "Too many CLIs are running on this box.", "\(full.text)")
        #expect(rig.host.chat(target.id) == nil && rig.host.closedChats.contains { $0 === target })
    }

    @Test func aMovedChatAndAnotherFoldersHistoryAreRefused() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.pastPage = { _, _, _ in nil }
        rig.host.arsenalSaid("own", hc)
        let me = try kit.caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        rig.host.close(target)
        target.setOwner(ChatOwner(host: "grant-mac", gen: 1, since: 0))
        let moved = await kit.ask("kore_open_chat", me, socket: socket, ["session": AgentRefs.short(target.id)])
        #expect(!moved.ok && moved.text == "That chat runs on another device now: open it there.", "\(moved.text)")
        #expect(rig.host.chat(target.id) == nil)

        let sub = rig.folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let served = try #require(rig.host.addFolder(sub.path))
        let there = try #require(rig.host.newChat(folder: served, provider: "claude", modelId: nil))
        rig.host.close(there)
        let below = await kit.ask("kore_open_chat", me, socket: socket, ["session": AgentRefs.short(there.id), "folder": served])
        #expect(!below.ok && below.text == HostDaemon.otherHistoryLine, "\(below.text)")
        rig.host.arsenalSaid("drive", hc)
        let at = await kit.ask("kore_open_chat", me, socket: socket, ["session": AgentRefs.short(there.id), "folder": served])
        #expect(at.ok && rig.host.chat(there.id) != nil, "\(at.text)")
    }

    @Test func whatAnOpenStartsWithIsOnDiskWithIt() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.pastPage = { _, _, _ in nil }
        rig.host.arsenalSaid("drive", hc)
        rig.host.arsenalSaid("drive", target)
        target.setOpener(ArsenalOpener(by: hc.id, turn: nil))
        rig.host.close(target)
        let later = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        guard case .success(let opened) = await rig.host.openSession(summary(target.id), folder: rig.folder.path, under: hc, need: .own) else {
            Issue.record("refused"); return
        }
        #expect(opened.opened)
        let disk = try #require(HostChat.load(rig.paths.chats.appendingPathComponent(target.id)))
        #expect(disk.record.closed == nil && disk.record.arsenal == nil && disk.record.arsenalByBox == true)
        #expect(disk.record.opener?.by == hc.id && disk.record.origins?.first == hc.id && disk.record.modeMost != nil)

        rig.sessions["claude"] = [SessionSummary(id: "sess-new", agent: .claude, title: "New", updated: Date())]
        guard case .success(let fresh) = await rig.host.openSession(summary("sess-new"), folder: rig.folder.path, under: hc, need: .own) else {
            Issue.record("refused"); return
        }
        let made2 = try #require(HostChat.load(rig.paths.chats.appendingPathComponent(fresh.hc.id)))
        #expect(made2.record.session == "sess-new" && made2.record.opener?.by == hc.id && made2.record.arsenalByBox == true && made2.record.modeMost != nil)

        hc.keepArchiveAtEnd(true)
        let order = rig.host.chats.map(\.id)
        #expect((order.firstIndex(of: target.id) ?? -1) > (order.firstIndex(of: later.id) ?? 99))
        rig.restart()
        try rig.host.start()
        #expect(rig.host.boxArsenal.archiveAtEnd == [hc.id])
        #expect(rig.host.chat(target.id)?.arsenalOrigins.first == hc.id)
        let again = rig.host.chats.map(\.id)
        #expect((again.firstIndex(of: target.id) ?? -1) > (again.firstIndex(of: later.id) ?? 99), "\(again)")
    }

    @Test func theBoxIsTheTiersOneWriter() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.pastPage = { _, _, _ in nil }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await client.call(target.id, .setArsenal("device", until: Self.soon())).ok)
        #expect(target.arsenal == "device")
        rig.host.arsenalSaid("drive", hc)
        target.setOpener(ArsenalOpener(by: hc.id, turn: nil))
        rig.host.close(target)
        guard case .success = await rig.host.openSession(summary(target.id), folder: rig.folder.path, under: hc, need: .own) else {
            Issue.record("refused"); return
        }
        #expect(target.arsenal == nil)

        let old = try await client.call(target.id, .setArsenal("device", until: Self.soon()))
        #expect(!old.ok && old.code == .conflict && target.arsenal == nil, "\(old)")
        client.send(ChatCall(id: "s1", chatId: target.id, command: .send(text: "hi", files: [], queued: nil, id: "m1"), arsenal: "device", arsenalUntil: Self.soon()))
        client.send(ChatFollow(chatId: target.id, after: nil, log: nil, arsenal: "drive"))
        try await until { client.frames.contains { (try? JSONDecoder().decode(ChatCallResult.self, from: $0))?.id == "s1" } }
        #expect(target.arsenal == nil)

        let seen = HostMeta.meta(target, raise: true).arsenalRev
        #expect(try await client.call(target.id, .setArsenal("drive", rev: seen)).ok && target.arsenal == "drive")
        let stale = try await client.call(target.id, .setArsenal("device", until: Self.soon(), rev: seen))
        #expect(!stale.ok && stale.code == .conflict && target.arsenal == "drive")
        #expect(try await client.call(target.id, .setArsenal("watch")).ok && target.arsenal == "watch")
        #expect(!(try await client.call(target.id, .setArsenal("drive")).ok) && target.arsenal == "watch")
    }

    @Test func deviceEndedAndStopAllStandOverAMacsMemory() async throws {
        let made = Made()
        let (rig, _, target) = try kit.rig(made)
        defer { rig.finish() }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        let past = Int64((Date().timeIntervalSince1970 - 60) * 1000)
        #expect(try await client.call(target.id, .setArsenal("device", until: Self.soon())).ok)
        target.reshape { $0.arsenalUntil = past }
        target.endArsenalIfDue()
        #expect(target.arsenal == "own")
        #expect(!(try await client.call(target.id, .setArsenal("device", until: Self.soon())).ok) && target.arsenal == "own")
        _ = rig.host.apply(.control(.arsenalStopAll, ControlArgs()), id: "x", control: .full) { _ in }
        #expect(target.arsenal == nil)
        #expect(!(try await client.call(target.id, .setArsenal("own")).ok) && target.arsenal == nil)
    }

    @Test func anOwedStopAllSparesOnlyWhatTheMacTurnedOnAfter() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("drive", hc)
        rig.host.arsenalSaid("own", target)
        var stop = ControlArgs()
        stop.spare = [hc.id, "no-such-chat"]
        _ = rig.host.apply(.control(.arsenalStopAll, stop), id: "s1", control: .full) { _ in }
        #expect(hc.arsenal == "drive" && target.arsenal == nil)
        _ = rig.host.apply(.control(.arsenalStopAll, ControlArgs()), id: "s2", control: .full) { _ in }
        #expect(hc.arsenal == nil)
    }

    @Test func aSleepingChatRanksAsItWillStart() async throws {
        var record = ChatRecord(id: "x", provider: "claude", folder: "/w", title: nil, session: nil, mode: "plan", modelId: nil, created: 0, effort: nil)
        record.planAllow = true
        let planning = HostDaemon.keptRank(record, provider: .claude)
        #expect(planning.unreviewed && !Chat.noFreer(planning.id, unreviewed: planning.unreviewed, than: "default", unreviewed: false))
        record.planAllow = nil
        record.alwaysAllowed = true
        #expect(HostDaemon.keptRank(record, provider: .claude).always)

        let codex = ProviderDescriptor.codex
        let level = codex.ceiling(picking: CodexModes.readOnly)
        #expect(codex.held("askForApproval", under: level) == "askForApproval")
        #expect(codex.held("askForApproval", under: level, most: CodexModes.readOnly) == CodexModes.readOnly)
        let claude = ProviderDescriptor.claude
        #expect(claude.held("acceptEdits", under: claude.ceiling(picking: "auto"), most: "auto") == "auto")
        #expect(claude.held("default", under: nil, most: "auto") == "default")

        let made = Made()
        let (rig, _, target) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.sleep(target)
        target.reshape {
            $0.modeCeiling = claude.ceiling(picking: "default")
            $0.modeMost = "default"
        }
        target.setMode("auto", raises: false)
        #expect(target.record.mode == "default" && target.record.modeCeiling == claude.ceiling(picking: "default"))
        target.setMode("auto")
        #expect(target.record.mode == "auto" && target.record.modeMost == nil)
    }

    @Test func anOpenedChatStaysAtTheCallersExactMode() async throws {
        let made = Made()
        let (rig, _, _) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.pastPage = { _, _, _ in nil }
        let caller = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil, mode: CodexModes.readOnly))
        let target = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil, mode: "askForApproval"))
        rig.host.arsenalSaid("drive", caller)
        target.setOpener(ArsenalOpener(by: caller.id, turn: nil))
        rig.host.close(target)
        guard case .success(let opened) = await rig.host.openSession(
            HistorySession(id: target.id, provider: "codex", title: "t", updatedAt: 0, archived: false, open: false), folder: rig.folder.path, under: caller,
            need: .own)
        else { Issue.record("refused"); return }
        #expect(opened.hc.record.mode == CodexModes.readOnly && opened.hc.record.modeMost == CodexModes.readOnly)
        let chat = try #require(rig.host.live(opened.hc))
        #expect(chat.controls.mode == CodexModes.readOnly && chat.modeMost == CodexModes.readOnly)
        chat.setMode("askForApproval", remember: false, raises: false)
        #expect(chat.controls.mode == CodexModes.readOnly)
        chat.setMode("askForApproval", remember: false)
        #expect(chat.controls.mode == "askForApproval" && chat.modeMost == nil)
    }

    @Test func aBoxChatHearsWhenTheWorkItSentEnds() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("drive", hc)
        let me = try kit.caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        _ = hc.chat?.arsenalSend("keep busy", from: "test")
        try await until { hc.running }
        let sent = await kit.ask("kore_send", me, socket: socket, ["chat": AgentRefs.short(target.id), "text": "build it"])
        #expect(sent.ok && data(sent.text)["message"] as? String == "Sent.", "\(sent.text)")
        try await until { target.running }
        let busy = try #require(made.all.last)
        busy.finish("build it")
        try await until { hc.chat?.pendingReports.isEmpty == false }
        let next = await kit.ask("kore_whoami", me, socket: socket)
        #expect(next.ok && next.text.contains("Reports: "), "\(next.text)")
        #expect(hc.chat?.pendingReports.isEmpty == true)
    }

    @Test func aPhonesReopenKeepsFullAccessAGrantsStartsAtAuto() async throws {
        let made = Made()
        let (rig, _, target) = try kit.rig(made)
        defer { rig.finish() }
        target.setMode("bypassPermissions")
        rig.host.close(target)
        let said = rig.host.historyOp(.historyOpen, ControlArgs(sessionId: target.id), id: "p1", phone: true, full: false) { _ in }
        #expect(said?.ok == true)
        #expect(target.record.mode == "bypassPermissions", "\(target.record.mode ?? "")")
        rig.host.close(target)
        let grant = rig.host.historyOp(.historyOpen, ControlArgs(sessionId: target.id), id: "g1", phone: false, full: false) { _ in }
        #expect(grant?.ok == true)
        #expect(target.record.mode == "auto" && (target.record.modeCeiling ?? .max) <= LinkPolicy.raiseCap.rawValue, "\(target.record.mode ?? "")")
    }

    @Test func deviceChangesAreRefusedFromAChatsShell() async throws {
        let made = Made()
        let (rig, hc, _) = try kit.rig(made)
        defer { rig.finish() }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sleep")
        shell.arguments = ["30"]
        try shell.run()
        defer { shell.terminate() }
        let pid = shell.processIdentifier
        #expect(rig.host.adminRefusal("allow", peer: pid) == nil)
        GuardRoots.shared.register(pid, start: GuardHere.process(pid)?.start, owner: .chat(hc.id))
        defer { GuardRoots.shared.ended(pid) }
        #expect(rig.host.adminRefusal("allow", peer: pid) == HostDaemon.adminInChatLine)
        #expect(HostServiceCommands.adminRefusal("allow", paths: rig.paths, inChat: true) == HostDaemon.adminInChatLine)
    }

    @Test func deviceChangesFailClosed() async throws {
        let made = Made()
        let (rig, _, _) = try kit.rig(made)
        defer { rig.finish() }
        let me = getpid()
        #expect(rig.host.adminRefusal("allow", peer: me, process: { _ in nil }, cgroup: { _ in nil }) == HostDaemon.adminUnknownLine)
        let service = "/user.slice/user-1000.slice/user@1000.service/app.slice/kore-host.service"
        let detached = rig.host.adminRefusal("allow", peer: me, cgroup: { _ in service })
        #expect(detached == HostDaemon.adminInChatLine)
        #expect(rig.host.adminRefusal("allow", peer: me, cgroup: { _ in nil }) == nil)
        #expect(HostDaemon.inService(service + "/chat", mine: service))
        #expect(!HostDaemon.inService("/user.slice/user-1000.slice/session-4.scope", mine: service))
        #expect(!HostDaemon.inService(service, mine: "/user.slice/user-1000.slice/session-4.scope"))
        #expect(!HostDaemon.inService(service, mine: nil))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let quiet = HostPaths(environment: ["HOME": root.path, "XDG_STATE_HOME": root.path, "XDG_RUNTIME_DIR": root.path])
        #expect(HostServiceCommands.adminRefusal("allow", paths: quiet, inChat: false, wait: 0.2) == nil)
        let lock = try HostLock(quiet.lock)
        defer { lock.release() }
        #expect(HostServiceCommands.adminRefusal("allow", paths: quiet, inChat: false, wait: 0.2) == HostServiceCommands.noAnswerLine)
    }

    @Test func withNoMacRemindersAndUnknownChatsSayWhy() async throws {
        let made = Made()
        let (rig, hc, _) = try kit.rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("drive", hc)
        let me = try kit.caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        let remind = await kit.ask("kore_remind", me, socket: socket, ["in": "10m", "text": "check"])
        #expect(!remind.ok && remind.text == HostDaemon.remindLine, "\(remind.text)")
        let read = await kit.ask("kore_read_chat", me, socket: socket, ["chat": "nothing-here"])
        #expect(!read.ok && read.text.hasPrefix("No chat on \(HostDaemon.boxName) matches"), "\(read.text)")
    }

    @Test func deviceSeesEveryBoxChat() async throws {
        let made = Made()
        let (rig, hc, _) = try kit.rig(made)
        defer { rig.finish() }
        let sub = rig.folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let served = try #require(rig.host.addFolder(sub.path))
        let far = try #require(rig.host.newChat(folder: served, provider: "claude", modelId: nil))
        rig.host.arsenalSaid("drive", hc)
        #expect(!rig.host.readable(hc).contains { $0 === far })
        rig.host.arsenalSaid("device", until: Self.soon(), hc)
        #expect(rig.host.readable(hc).contains { $0 === far })
    }

    @Test func aPhonesForcedCloseKeepsWhatWouldBeLost() async throws {
        let made = Made()
        let (rig, _, target) = try kit.rig(made)
        defer { rig.finish() }
        _ = target.setDraft("half a thought")
        let args = ControlArgs(chatId: target.id, force: true)
        let said = rig.host.apply(.control(.chatClose, args), id: "p1", control: .act, phone: true) { _ in }
        #expect(said?.ok == false && said?.code == .confirmClose && rig.host.chat(target.id) != nil, "\(String(describing: said))")
    }

    @Test func aHelperAloneInItsWindowClosesOrArchivesItself() async throws {
        let made = Made()
        let (rig, hc, other) = try kit.rig(made)
        defer { rig.finish() }
        let sub = rig.folder.appendingPathComponent("helpers")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let served = try #require(rig.host.addFolder(sub.path))
        let helper = try #require(rig.host.newChat(folder: served, provider: "claude", modelId: nil))
        rig.host.spentNew(helper, by: hc)
        #expect(!rig.host.lastTab(helper, by: hc), "its opener opened all of that window")
        #expect(rig.host.archiveHold(helper, by: helper) == nil, "a helper alone in its window archives itself at turn end")
        #expect(rig.host.lastTab(helper, by: other), "another chat didn't open it")
        let stranger = try #require(rig.host.newChat(folder: served, provider: "claude", modelId: nil))
        #expect(!rig.host.lastTab(helper, by: other) && !rig.host.lastTab(stranger, by: hc), "two tabs: neither is the last")
        rig.host.close(helper)
        #expect(rig.host.lastTab(stranger, by: hc) && rig.host.archiveHold(stranger, by: stranger) != nil, "the owner's own chat stays for the owner")
    }

    @Test func theBoxsWordsAssumeNoMac() {
        let text = HostServices.instructions(host: "mybox") + HostServices.toolInstructions
        #expect(!text.contains("on their Mac.") && text.contains("whether or not Kore on the user's Mac or phone is connected"))
    }
}
