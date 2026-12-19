import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("kore-host, a chat's operations", .serialized, .ownClock)
@MainActor
struct ChatOpsTests {
    func rig(_ backend: StreamStandIn) throws -> (HostRig, HostChat) {
        let rig = try HostRig()
        try rig.host.start()
        rig.host.services.backend = { _, _ in backend }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku"))
        return (rig, hc)
    }

    func apply(_ rig: HostRig, _ kind: ControlKind, _ args: ControlArgs, _ control: GrantControl) async throws -> LinkMessage.Result {
        var later: LinkMessage.Result?
        if let now = rig.host.apply(.control(kind, args), id: kind.rawValue, control: control, reply: { later = $0 }) { return now }
        try await until { later != nil }
        return later!
    }

    @Test func callsKeepTheChatsOwnStateOnTheBox() async throws {
        let backend = StreamStandIn()
        let (rig, hc) = try rig(backend)
        defer { rig.finish() }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)

        #expect(try await client.call(hc.id, .rename("  Plan the release ")).ok)
        #expect(hc.record.title == "Plan the release" && !hc.cliRunning && !backend.calls.contains("start"))
        client.send(ChatFollow(chatId: hc.id, after: nil, log: nil))
        try await until { backend.calls.contains("start") }
        #expect(try await client.call(hc.id, .rename("Ship it")).ok)
        #expect(backend.calls.contains("rename Ship it") && hc.record.title == "Ship it" && hc.title == "Ship it")

        #expect(try await client.call(hc.id, .setAutoCompact(70)).ok)
        #expect(try await client.call(hc.id, .setDraft("/review the diff")).ok)
        #expect(hc.chat?.context.autoCompactAt == 70)
        #expect(try await client.call(hc.id, .setArsenal("own")).ok)
        let meta = HostMeta.meta(hc, raise: true)
        #expect(meta.controls?.autoCompactAt == 70 && meta.controls?.draftRev == 1 && meta.arsenal == "own")
        #expect(try await client.call(hc.id, .draft).value?.text == "/review the diff")
        #expect(try await client.call(hc.id, .setDraft("/review the diff")).value?.bool == false)
        #expect(try await client.call(hc.id, .setArsenal(nil)).ok)
        #expect(HostMeta.meta(hc, raise: true).arsenal == "off")

        #expect(try await client.call(hc.id, .setAutoCompact(150)).code == .invalid)
        #expect(try await client.call(hc.id, .setArsenal("full")).code == .invalid)
        #expect(try await client.call(hc.id, .setDraft(String(repeating: "x", count: 70_000))).code == .invalid)

        let id = hc.id
        client.close()
        rig.restart()
        let again = try #require(rig.host.chat(id))
        #expect(again.record.title == "Ship it" && again.record.draft == "/review the diff" && again.record.autoCompact == 70)
        #expect(HostMeta.meta(again, raise: true).controls?.autoCompactAt == 70)
        #expect(again.live(services: rig.host.services).context.autoCompactAt == 70)
        again.setAutoCompact(nil)
        #expect(again.record.autoCompact == 0 && HostMeta.meta(again, raise: true).controls?.autoCompactAt == nil)
    }

    @Test func aWindowClosesItsChatsAskingWhileOneWorks() async throws {
        let backend = StreamStandIn()
        let (rig, hc) = try rig(backend)
        defer { rig.finish() }
        let window = HostDaemon.windowID(hc.record.folder)
        #expect(try await apply(rig, .windowClose, ControlArgs(windowId: window), .watch).code == .deniedControl)
        #expect(try await apply(rig, .windowClose, ControlArgs(), .act).code == .invalid)
        #expect(try await apply(rig, .windowClose, ControlArgs(windowId: "w_gone"), .act).code == .goneWindow)
        #expect(LinkPolicy.checkBox(.windowClose, ControlArgs(windowId: window), nil, control: .standard) == .allow)
        #expect(try await apply(rig, .windowClose, ControlArgs(windowId: window), .act).ok)
        #expect(rig.host.chat(hc.id) == nil)
        #expect(try await apply(rig, .tabReopen, ControlArgs(sourceId: hc.id), .act).ok)
    }

    @Test func aPhonesMessageDuringACompactionWaitsThenGoes() async throws {
        let backend = StreamStandIn()
        let (rig, hc) = try rig(backend)
        defer { rig.finish() }
        #expect(rig.host.apply(.send(chatId: hc.id, text: "first"), id: "s1", control: .act) { _ in }?.ok == true)
        try await until { hc.chat?.transcriptView.entries.contains { $0.kind == .answer } == true && hc.chat?.isBusy == false }
        let chat = try #require(hc.chat)
        backend.sink.yield(.compactionStarted(auto: false))
        try await until { chat.context.compacting }
        #expect(rig.host.apply(.send(chatId: hc.id, text: "after it"), id: "s2", control: .act) { _ in }?.ok == true)
        #expect(chat.heldForCompactionCount == 1 && !backend.calls.contains { $0.hasPrefix("send after it") })
        backend.sink.yield(.compacted(at: .now, from: 1000, auto: false))
        try await until { backend.calls.contains { $0.hasPrefix("send after it") } }
        #expect(chat.heldForCompactionCount == 0)
    }

    @Test func rollbackNeedsAMessageAndAnIdleChat() async throws {
        let backend = StreamStandIn()
        let (rig, hc) = try rig(backend)
        defer { rig.finish() }
        #expect(try await apply(rig, .chatRollback, ControlArgs(chatId: hc.id), .act).code == .invalid)
        #expect(try await apply(rig, .chatRollback, ControlArgs(chatId: hc.id, entryId: "nope"), .act).code == .invalid)
        #expect(try await apply(rig, .chatRollback, ControlArgs(chatId: hc.id, entryId: "x"), .watch).code == .deniedControl)
    }

    @Test func clientsDoTheSameUnderTheirGrant() async throws {
        let backend = StreamStandIn()
        let (rig, hc) = try rig(backend)
        defer { rig.finish() }
        #expect(try await apply(rig, .chatRename, ControlArgs(chatId: hc.id, title: "From the client"), .act).ok)
        #expect(hc.record.title == "From the client")
        #expect(try await apply(rig, .chatSetAutoCompact, ControlArgs(chatId: hc.id, at: 60), .act).ok)
        #expect(hc.record.autoCompact == 60)
        #expect(try await apply(rig, .chatSetDraft, ControlArgs(chatId: hc.id, text: "half done"), .act).ok)
        #expect(hc.record.draft == "half done")
        let seen = HostMeta.meta(hc)
        #expect(seen.controls?.draft == "half done" && seen.controls?.draftRev == 1 && seen.controls?.autoCompactAt == 60 && seen.arsenal == "off")
        #expect(try await apply(rig, .chatSetArsenal, ControlArgs(chatId: hc.id, tier: "drive"), .act).code == .deniedControl)
        #expect(try await apply(rig, .chatSetArsenal, ControlArgs(chatId: hc.id, tier: "drive"), .full).ok)
        #expect(hc.arsenal == "drive")
        #expect(try await apply(rig, .chatSetArsenal, ControlArgs(chatId: hc.id, tier: "device"), .full).ok)
        #expect(hc.arsenal == "own" && HostMeta.meta(hc).arsenal == "own")
        rig.host.arsenalSaid("device", until: Int64((Date().timeIntervalSince1970 + 3600) * 1000), hc)
        #expect(hc.arsenal == "device" && HostMeta.meta(hc).arsenal == "device")
        #expect(rig.host.welcome(control: .full).caps.contains(BoxTools.deviceCap))
        #expect(BoxTools.said("device", caps: []) == "drive" && BoxTools.said("device", caps: [BoxTools.deviceCap]) == "device")
        #expect(BoxTools.said("own", caps: []) == "own" && BoxTools.said(nil, caps: []) == nil)
        #expect(try await apply(rig, .chatSetArsenal, ControlArgs(chatId: hc.id, tier: "full"), .full).code == .invalid)
        #expect(try await apply(rig, .arsenalStopAll, ControlArgs(), .act).ok)
        #expect(hc.arsenal == nil)
        #expect(try await apply(rig, .chatSendAtReset, ControlArgs(chatId: hc.id, text: "go on"), .act).code == .deniedControl)
        #expect(try await apply(rig, .chatSendAtReset, ControlArgs(chatId: hc.id, text: "go on"), .full).code == .busy)
        #expect(try await apply(rig, .chatSendAtReset, ControlArgs(chatId: hc.id, text: "!ls"), .full).code == .command)
        #expect(try await apply(rig, .chatContinue, ControlArgs(chatId: hc.id), .act).code == .deniedControl)
        #expect(try await apply(rig, .chatRename, ControlArgs(chatId: hc.id, title: "a\nb"), .act).code == .invalid)
        #expect(try await apply(rig, .chatRename, ControlArgs(chatId: hc.id, title: "x"), .watch).code == .deniedControl)

        #expect(rig.host.apply(.send(chatId: hc.id, text: "plan it"), id: "s1", control: .act) { _ in }?.ok == true)
        try await until { hc.chat?.transcriptView.entries.contains { $0.kind == .answer } == true && hc.chat?.isBusy == false }
        let chat = try #require(hc.chat)
        let message = try #require(chat.transcriptView.entries.first { $0.kind == .user })
        let recent = HostMeta.meta(hc)
        #expect(recent.lastAt != nil && hc.record.lastAt == recent.lastAt)
        #expect(recent.last != nil && recent.last != "You: plan it")
        #expect(try await apply(rig, .chatRetry, ControlArgs(chatId: hc.id), .act).code == .busy)
        #expect(try await apply(rig, .chatRetry, ControlArgs(chatId: hc.id, turnId: "t9"), .act).code == .busy)
        #expect(try await apply(rig, .chatCompact, ControlArgs(chatId: hc.id, instructions: "keep the plan"), .act).ok)
        try await until { backend.calls.contains("compact keep the plan") }
        try await until { !chat.context.compacting }
        #expect(try await apply(rig, .chatContinue, ControlArgs(chatId: hc.id), .full).ok)
        try await until { backend.calls.contains { $0.hasPrefix("send Continue") } }
        try await until { !chat.isBusy }

        let fork = try await apply(rig, .chatFork, ControlArgs(chatId: hc.id, entryId: message.id.uuidString), .act)
        #expect(fork.ok)
        let made = try #require(fork.chatId.flatMap(rig.host.chat))
        #expect(made.record.forkFrom == "s1" && made.record.forkAt == message.source)
        #expect(made.record.title == "From the client (fork)" && made.record.draft == "plan it" && made.record.modelId == "haiku")
        #expect(fork.windowId == HostDaemon.windowID(rig.folder.path))
        #expect(try await apply(rig, .chatFork, ControlArgs(chatId: hc.id), .act).code == .invalid)
        #expect(try await apply(rig, .chatFork, ControlArgs(chatId: hc.id, entryId: "nope"), .act).code == .invalid)
    }

    @Test func historyListsOpenChatsAsOpenWithClosedAndPastOnes() async throws {
        let rig = try HostRig()
        try rig.host.start()
        rig.host.services.backend = { _, _ in StreamStandIn() }
        defer { rig.finish() }
        let window = HostDaemon.windowID(rig.folder.path)
        let at = { (s: Double) in Date(timeIntervalSince1970: 1_700_000_000 + s) }
        let claude = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil, title: "Slack", session: "s1"))
        let codex = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil, title: "Codex open", session: "th1"))
        let fresh = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil, title: "Fresh"))
        let closed = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil, title: "Closed", session: "s2"))
        rig.host.close(closed)
        rig.sessions["claude"] = [
            SessionSummary(id: "s1", agent: .claude, title: "Slack (CLI)", updated: at(100)),
            SessionSummary(id: "s2", agent: .claude, title: "Closed (CLI)", updated: at(150)),
            SessionSummary(id: "past1", agent: .claude, title: "Old work", updated: at(0)),
        ]
        rig.sessions["codex"] = [
            SessionSummary(id: "th1", agent: .codex, title: "Codex (CLI)", updated: at(200)),
            SessionSummary(id: "th0", agent: .codex, title: "Old codex", updated: at(300)),
        ]
        let ms = { (d: Date) in Int64(d.timeIntervalSince1970 * 1000) }

        let listed = await rig.host.history(windowId: window, query: nil, archived: false)
        #expect(listed.map(\.id) == [closed.id, fresh.id, "th0", codex.id, claude.id, "past1"])
        #expect(listed.filter(\.open).map(\.id) == [fresh.id, codex.id, claude.id])
        #expect(listed.map(\.title) == ["Closed", "Fresh", "Old codex", "Codex open", "Slack", "Old work"])
        #expect(listed.map(\.provider) == ["claude", "codex", "codex", "codex", "claude", "claude"])
        #expect(listed.map(\.sessionId) == ["s2", nil, nil, "th1", "s1", nil])
        let updated = Dictionary(uniqueKeysWithValues: listed.map { ($0.id, $0.updatedAt) })
        #expect(updated[claude.id] == ms(at(100)) && updated[codex.id] == ms(at(200)) && updated[fresh.id] == ms(fresh.lastUsed))
        #expect(await rig.host.history(windowId: window, query: nil, archived: true).isEmpty)
        #expect(await rig.host.history(windowId: window, query: "slack", archived: false).map(\.id) == [claude.id])
        #expect(await rig.host.history(windowId: window, query: "open codex", archived: false).map(\.id) == [codex.id])

        let count = rig.host.chats.count
        for (session, chat) in [(claude.id, claude), ("s1", claude), ("th1", codex)] {
            let opened = try await apply(rig, .historyOpen, ControlArgs(windowId: window, sessionId: session), .act)
            #expect(opened.ok && opened.chatId == chat.id && opened.windowId == window)
        }
        #expect(rig.host.chats.count == count)
    }

    @Test func historyListsClosedChatsAndPastSessionsAndKeepsRenamesAndArchives() async throws {
        let backend = StreamStandIn()
        let (rig, hc) = try rig(backend)
        defer { rig.finish() }
        let window = HostDaemon.windowID(rig.folder.path)
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        rig.sessions["claude"] = [
            SessionSummary(id: "past1", agent: .claude, title: "Old work", updated: old),
            SessionSummary(id: "s1", agent: .claude, title: "Mine", updated: old),
        ]
        rig.sessions["codex"] = [SessionSummary(id: "thread1", agent: .codex, title: "Codex work", updated: old, archived: true)]
        _ = hc.live(services: rig.host.services)
        await hc.chat?.startOnce()
        for _ in 0..<100 where hc.chat?.status.sessionId != "s1" { try await Task.sleep(for: .milliseconds(20)) }
        hc.noted(try #require(hc.chat))
        #expect(hc.record.session == "s1")
        rig.host.close(hc)

        var listed = await rig.host.history(windowId: window, query: nil, archived: false)
        #expect(listed.map(\.id) == [hc.id, "past1"])
        #expect(await rig.host.history(windowId: window, query: nil, archived: true).map(\.id) == ["thread1"])
        #expect(await rig.host.history(windowId: window, query: "old", archived: false).map(\.id) == ["past1"])

        #expect(try await apply(rig, .historyRename, ControlArgs(title: "Older work", sessionId: "past1"), .act).ok)
        #expect(try await apply(rig, .historyRename, ControlArgs(title: "Closed one", sessionId: hc.id), .act).ok)
        #expect(try await apply(rig, .historyArchive, ControlArgs(on: true, sessionId: hc.id), .act).ok)
        listed = await rig.host.history(windowId: window, query: nil, archived: false)
        #expect(listed.map(\.title) == ["Older work"])
        #expect(await rig.host.history(windowId: window, query: nil, archived: true).map(\.title) == ["Closed one", "Codex work"])
        #expect(try await apply(rig, .historyArchive, ControlArgs(on: true, sessionId: "past1"), .act).ok)
        #expect(await rig.host.history(windowId: window, query: nil, archived: false).isEmpty)
        #expect(try await apply(rig, .historyArchive, ControlArgs(on: false, sessionId: "past1"), .act).ok)
        let kept = rig.paths.state.appendingPathComponent("history.json")
        #expect((try FileManager.default.attributesOfItem(atPath: kept.path)[.posixPermissions] as? Int) == 0o600)

        let opened = try await apply(rig, .historyOpen, ControlArgs(windowId: window, provider: "claude", sessionId: "past1"), .act)
        let resumed = try #require(opened.chatId.flatMap(rig.host.chat))
        #expect(resumed.record.session == "past1" && resumed.record.title == "Older work" && resumed.record.provider == "claude")
        #expect(await rig.host.history(windowId: window, query: nil, archived: false).map { "\($0.id) \($0.open)" } == ["\(resumed.id) true"])
        let back = try await apply(rig, .historyOpen, ControlArgs(sessionId: hc.id), .act)
        #expect(back.chatId == hc.id && rig.host.chat(hc.id)?.title == "Closed one")
        #expect(try await apply(rig, .historyOpen, ControlArgs(windowId: window, provider: "claude", sessionId: "nope"), .act).code == .goneSession)
        #expect(try await apply(rig, .historyOpen, ControlArgs(sessionId: "nope"), .act).code == .goneWindow)
        #expect(try await apply(rig, .historyRename, ControlArgs(title: "x"), .act).code == .invalid)

        let act = try GrantStore(rig.paths.grants).allow("phone-ish", control: .act, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: act)
        #expect(client.frames.contains { (try? LinkMessage.decode($0)).map { if case .welcome(let w) = $0 { w.caps.contains("history") } else { false } } ?? false })
        client.socket.send(.historyList(id: "h1", windowId: window, query: nil, archived: true, offset: 0))
        try await until { client.frames.contains { if case .historyPage("h1", _, let s, _)? = try? LinkMessage.decode($0) { s.map(\.id) == ["thread1"] } else { false } } }
        let watch = try GrantStore(rig.paths.grants).allow("watcher", control: .watch, socket: rig.paths.socket)
        let watcher = try await StreamClient(rig, grant: watch)
        watcher.socket.send(.historyList(id: "h2", windowId: window, query: nil, archived: false, offset: 0))
        try await until { watcher.frames.contains { if case .result(let r)? = try? LinkMessage.decode($0) { r.id == "history.list:h2" && r.code == .deniedControl } else { false } } }
    }
}
