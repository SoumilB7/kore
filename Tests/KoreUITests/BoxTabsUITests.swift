import Foundation
import HostClient
import KoreCore
import LinkProtocol
import Testing

@testable import KoreUI
@testable import src

@Suite("box window tabs from deltas", .ownCeilings) @MainActor
struct BoxTabsUITests {
    @MainActor final class Script {
        let transport: PipeTransport
        private(set) var got: [[String: Any]] = []
        private(set) var traffic = 0
        private var pump: Task<Void, Never>?

        init(_ transport: PipeTransport) {
            self.transport = transport
            try? transport.start()
            pump = Task { [weak self] in
                for await event in transport.events {
                    guard case .frame(let data) = event else { continue }
                    self?.got.append((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
                    self?.traffic += 1
                }
            }
        }

        func send(_ message: LinkMessage) {
            traffic += 1
            transport.send((try? message.encoded()) ?? Data())
        }
        func send(json: [String: Any]) {
            traffic += 1
            transport.send((try? JSONSerialization.data(withJSONObject: json)) ?? Data())
        }

        func next(_ type: String) async -> [String: Any]? {
            var found: [String: Any]?
            _ = await BoxTabsUITests.wait(traffic: { self.traffic }) {
                guard let i = self.got.firstIndex(where: { $0["t"] as? String == type }) else { return false }
                found = self.got.remove(at: i)
                return true
            }
            return found
        }

        func command(_ type: String) async -> [String: Any]? {
            var found: [String: Any]?
            _ = await BoxTabsUITests.wait(traffic: { self.traffic }) {
                guard let i = self.got.firstIndex(where: { $0["t"] as? String == "cmd" && ($0["cmd"] as? [String: Any])?["type"] as? String == type }) else {
                    return false
                }
                found = self.got.remove(at: i)
                return true
            }
            return found
        }
    }

    static let turns = 1_500

    static func wait(turns: Int = BoxTabsUITests.turns, traffic: () -> Int = { 0 }, _ condition: () -> Bool) async -> Bool {
        var quiet = 0
        var seen = traffic()
        while quiet < turns {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
            let now = traffic()
            quiet = now == seen ? quiet + 1 : 0
            seen = now
        }
        return condition()
    }
    static let folder = "/home/me/app"
    static let window = BoxFolder.windowId(folder)

    func meta(_ id: String, _ title: String) -> ChatMeta {
        ChatMeta(
            id: id, provider: "claude", title: title, state: .idle, mode: .init(id: "default", level: .manual), modeIds: ["default"],
            allowedModeIds: ["default"], model: "Haiku", queued: 0, running: false, cards: [], can: .init(send: true, stop: false))
    }

    func windows(_ ids: [String], home: [String] = []) -> [LinkWindow] {
        func tabs(_ ids: [String]) -> [LinkTab] { ids.enumerated().map { LinkTab(id: "t\($0.offset)", kind: .chat, title: "", chatId: $0.element) } }
        return [
            LinkWindow(id: BoxFolder.windowId("/home/me"), name: "me", path: "~", tabs: tabs(home), activeTabId: nil),
            LinkWindow(id: Self.window, name: "app", path: "~/app", tabs: tabs(ids), activeTabId: nil),
        ]
    }

    func ids(_ workspace: Workspace) -> [String] { workspace.tabs.compactMap { ($0.chat?.services as? BoxChatServices)?.chatId } }

    func until(_ script: Script, _ condition: () -> Bool) async -> Bool { await Self.wait(traffic: { script.traffic }, condition) }

    @MainActor final class Flag { var on = false }

    static func holdMainThread(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    @Test func aStarvedMainActorDoesNotFailAWait() async {
        let answered = Flag()
        Task { @MainActor in
            Self.holdMainThread(0.2)
            Task { @MainActor in answered.on = true }
        }
        #expect(await Self.wait(turns: 5) { answered.on })
    }

    @Test func aWaitEndsOnlyOnTheBoxsSilence() async {
        var frames = 0, looks = 0
        let talking = await Self.wait(turns: 3, traffic: { frames }) {
            looks += 1
            frames += 1
            return looks > 10
        }
        #expect(talking && looks == 11)
        looks = 0
        let silent = await Self.wait(turns: 3) {
            looks += 1
            return false
        }
        #expect(!silent && looks == 4)
    }

    func rig() async throws -> (Script, BoxBinding, Workspace) {
        let toHost = Pipe(), toMac = Pipe()
        let mac = PipeTransport(input: toMac.fileHandleForReading, output: toHost.fileHandleForWriting)
        let script = Script(PipeTransport(input: toHost.fileHandleForReading, output: toMac.fileHandleForWriting))
        let alias = "tabsbox-\(UUID().uuidString.prefix(6))"
        let cache = HostCache(alias: alias, root: FileManager.default.temporaryDirectory.appendingPathComponent("kore-tabs-\(UUID().uuidString)"))
        HostConnection.adopt(HostConnection(alias: alias, cache: cache) { mac })
        let box = BoxBinding(alias: alias, folder: Self.folder)
        let workspace = Workspace(folder: box.folderURL, restore: false, box: box)
        box.workspace = workspace
        box.windowOpened()
        script.send(.challenge(nonce: "bm9uY2U="))
        _ = try #require(await script.next("hello"))
        script.send(.snapshot(rev: 1, windows: windows(["c1"]), chats: [meta("c1", "Main-struc")]))
        #expect(await until(script) { ids(workspace) == ["c1"] })
        return (script, box, workspace)
    }

    @Test func aChatOpenedElsewhereComesInFromADelta() async throws {
        let (script, box, workspace) = try await rig()
        defer { box.windowClosed() }
        #expect(box.connection.folders.isEmpty)
        script.send(.delta(rev: 2, windows: windows(["c1", "c2"], home: ["h1"]), chats: [meta("c2", "From the phone"), meta("h1", "Home")], removed: nil))
        #expect(await until(script) { ids(workspace) == ["c1", "c2"] })
        #expect(workspace.tabs.last?.chat?.title == "From the phone")
        script.send(.delta(rev: 3, windows: nil, chats: [meta("c2", "From the phone")], removed: nil))
        try await Task.sleep(for: .milliseconds(100))
        #expect(ids(workspace) == ["c1", "c2"])
    }

    @Test func aChatMadeHereIsOneTabThoughTheBoxListsItFirst() async throws {
        let (script, box, workspace) = try await rig()
        defer { box.windowClosed() }
        let tab = ChatTab()
        let chat = box.newChat(.claude)
        tab.chat = chat
        workspace.tabs.append(tab)
        let starting = Task { await chat.start() }
        defer { starting.cancel() }
        let made = try #require(await script.command("chat.new"))
        script.send(.delta(rev: 2, windows: windows(["c1", "c9"]), chats: [meta("c9", "New")], removed: nil))
        try await Task.sleep(for: .milliseconds(100))
        #expect(ids(workspace) == ["c1"])
        script.send(.result(.init(id: try #require(made["id"] as? String), ok: true, chatId: "c9", windowId: Self.window)))
        #expect(await until(script) { ids(workspace) == ["c1", "c9"] })
        try await Task.sleep(for: .milliseconds(100))
        #expect(ids(workspace) == ["c1", "c9"] && workspace.tabs.count == 2)
    }

    @Test func historyAsksForTheFolderWindowBeforeFoldersAreListed() async throws {
        let (script, box, _) = try await rig()
        defer { box.windowClosed() }
        let listing = Task { await box.closedHistory() }
        let ask = try #require(await script.next("history.list"))
        #expect(ask["windowId"] as? String == Self.window)
        let row = HistorySession(id: "c0", provider: "claude", title: "Session status inquiry", updatedAt: 1_700_000_000_000, archived: false, open: false)
        script.send(.historyPage(id: try #require(ask["id"] as? String), windowId: Self.window, sessions: [row], more: false))
        #expect(await listing.value.map(\.title) == ["Session status inquiry"])
    }

    @Test func historyOpenOfAHeldChatFocusesItsTabAndMakesNoSecondChat() async throws {
        let (script, box, workspace) = try await rig()
        defer { box.windowClosed() }
        script.send(json: [
            "t": "welcome", "proto": ["major": 1, "minor": 10], "epoch": "e1", "host": ["name": "box", "koreVersion": "1", "kind": "box"],
            "providers": [], "policy": ["sendMaxLevel": 4, "control": "full"], "caps": ["tx", "control", "stream", "history"],
        ])
        #expect(await until(script) { box.connection.keepsHistory })
        let original = try #require(workspace.tabs.first?.chat)
        let folderName = workspace.folder.lastPathComponent
        func shown() -> [Chat] {
            workspace.tabs.flatMap { [$0.chat].compactMap { $0 } + ($0.board?.orderedChats ?? []) }.filter {
                ($0.services as? BoxChatServices)?.chatId == "c1"
            }
        }

        workspace.newTab()
        workspace.open(SessionSummary(id: "c1", agent: .claude, title: "Main-struc", updated: .now))
        #expect(workspace.activeTab.chat === original)
        #expect(!script.got.contains { ($0["cmd"] as? [String: Any])?["type"] as? String == "history.open" })

        workspace.newTab()
        let count = workspace.tabs.count
        workspace.open(SessionSummary(id: "749491e6", agent: .claude, title: "Main-struc", updated: .now))
        let ask = try #require(await script.command("history.open"))
        #expect((ask["cmd"] as? [String: Any])?["sessionId"] as? String == "749491e6")
        script.send(.result(.init(id: try #require(ask["id"] as? String), ok: true, chatId: "c1", windowId: Self.window)))
        #expect(await until(script) { workspace.activeTab.chat === original })
        #expect(workspace.tabs.count == count && shown().count == 1 && shown().first === original)
        #expect(box.shownChat("c1") === original)

        let services = try #require(original.services as? BoxChatServices)
        #expect(services.connection === box.connection && services.chatId == "c1" && !services.mirror)
        #expect(original.title == "Main-struc" && original.folder == box.folderURL && workspace.folder.lastPathComponent == folderName)
        #expect(original.commands.summary.total == 0 && original.transcript.agentSummary.total == 0)

        workspace.close(try #require(workspace.tabs.first { $0.chat === original }))
        box.show("c1")
        let back = try #require(shown().first)
        #expect(shown().count == 1 && workspace.activeTab.chat === back && back !== original)
    }

    func answerHistory(_ script: Script, _ rows: [HistorySession]) async throws {
        for _ in 0..<2 {
            let ask = try #require(await script.next("history.list"))
            let archived = ask["archived"] as? Bool == true
            script.send(.historyPage(id: try #require(ask["id"] as? String), windowId: Self.window, sessions: archived ? [] : rows, more: false))
        }
    }

    @Test func aBoxChatWaitingOnACardWhileUnfollowedShowsThePointNotTheDoneDot() async throws {
        let (script, box, workspace) = try await rig()
        defer { box.windowClosed() }
        let tab = try #require(workspace.tabs.first)
        let chat = try #require(tab.chat)
        try #require(!box.connection.isFollowed("c1"))
        #expect(chat.needsYou == nil)
        let card = AttnItem(chatId: "c1", provider: "claude", window: Self.window, chatTitle: "Main-struc", kind: .question, cardId: "k1")
        script.send(.attnState(aid: 1, open: [card], recent: []))
        #expect(await until(script) { chat.boxAttention == .waiting })
        #expect(chat.approvals.ask == nil && chat.needsYou == .question && NeedsYou.ask(tab) == .question)
        #expect(NeedsYou.waiting(workspace.tabs).first === chat)
    }

    @Test func arsenalOpenInABoxWindowOpensOnTheBox() async throws {
        let (script, box, workspace) = try await rig()
        defer { box.windowClosed() }
        script.send(json: [
            "t": "welcome", "proto": ["major": 1, "minor": 10], "epoch": "e1", "host": ["name": "box", "koreVersion": "1", "kind": "box"],
            "providers": [], "policy": ["sendMaxLevel": 4, "control": "full"], "caps": ["tx", "control", "stream", "history"],
        ])
        #expect(await until(script) { box.connection.keepsHistory })
        let caller = try #require(workspace.tabs.first?.chat)
        let opening = Task { await workspace.arsenalOpen(session: "5e55f00d", under: caller) }

        let row = HistorySession(id: "5e55f00d-past", provider: "claude", title: "Old plans", updatedAt: 1_700_000_000_000, archived: false, open: false)
        try await answerHistory(script, [row])
        let ask = try #require(await script.command("history.open"))
        #expect((ask["cmd"] as? [String: Any])?["sessionId"] as? String == "5e55f00d-past")
        #expect(((ask["cmd"] as? [String: Any])?["settings"] as? [String: Any])?["modeCeiling"] as? Int == 1)
        script.send(.result(.init(id: try #require(ask["id"] as? String), ok: true, chatId: "c2", windowId: Self.window)))
        guard case .success(let (opened, new)) = await opening.value else { Issue.record("not opened"); return }
        #expect(new && opened.arsenal == nil && opened.arsenalByAgent)
        #expect((opened.services as? BoxChatServices)?.chatId == "c2" && workspace.activeTab.chat === opened)
        let count = workspace.tabs.count

        workspace.newTab()
        let again = Task { await workspace.arsenalOpen(session: "5e55f00d-past", under: caller) }
        #expect(await until(script) { script.got.contains { $0["t"] as? String == "history.list" || $0["t"] as? String == "cmd" } })
        if script.got.contains(where: { $0["t"] as? String == "history.list" }) {
            let open = HistorySession(id: "5e55f00d-past", provider: "claude", title: "Old plans", updatedAt: 1_700_000_000_000, archived: false, open: true)
            try await answerHistory(script, [open])
        }
        let second = try #require(await script.command("history.open"))
        script.send(.result(.init(id: try #require(second["id"] as? String), ok: true, chatId: "c2", windowId: Self.window)))
        guard case .success(let (same, newAgain)) = await again.value else { Issue.record("not in front"); return }
        #expect(same === opened && !newAgain && workspace.activeTab.chat === opened && workspace.tabs.count == count + 1)
    }
}
