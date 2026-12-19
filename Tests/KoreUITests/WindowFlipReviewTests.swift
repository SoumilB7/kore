import AppKit
import Foundation
import HostClient
import KoreCore
import KoreModel
import LinkProtocol
import Testing

@testable import KoreUI
@testable import src

extension WindowFlipTests {
    static let mine = "a1110000-0000-4000-8000-000000000000"
    static let yours = "b2220000-0000-4000-8000-000000000000"

    func edited(_ r: Rig, _ name: String) async throws -> FileDocument {
        let url = r.mac.appendingPathComponent(name)
        try Data("first\n".utf8).write(to: url)
        let manual = FileAutoSave(defaults: nil)
        manual.isEnabled = false
        let document = FileDocument(url: url, autoSave: manual)
        document.load()
        await document.pendingRead?.value
        document.storage.replaceCharacters(in: NSRange(location: 0, length: document.storage.length), with: "second\n")
        document.edited()
        return document
    }

    @Test func aChatHereWhileTheWindowRunsOnTheBoxRefusesEveryWayIn() throws {
        let r = try Rig()
        defer { r.finish() }
        let seen = MacSides.shared
        seen.use(r.root.appendingPathComponent("hosts"))
        defer { seen.use(HostCache.root()) }
        SyncPairList.shared.pair(mac: r.mac, alias: "mybox", box: "/home/me/app")
        defer { SyncPairList.shared.unpair(alias: "mybox", box: "/home/me/app") }
        seen.heard("mybox", "/home/me/app", WindowSide(gen: 1, op: "f1"))
        let line = try #require(seen.held(r.mac))
        #expect(seen.held(r.mac.appendingPathComponent("src")) == line)
        let chat = Chat(provider: .claude, folder: r.mac)
        var said: String?
        let sent = chat.sendFromLink("hi", done: { if case .failure(let error) = $0 { said = "\(error)" } })
        #expect(!sent)
        #expect(said == line)
        guard case .failure(let refusal) = chat.arsenalSend("hi", from: "Kore-main") else { return #expect(Bool(false)) }
        #expect(refusal.message == line)
        #expect(TerminalPanel(folder: r.mac).newShell().session?.failure == line)

        seen.heard("mybox", "/home/me/app", WindowSide(host: "mac", gen: 2, op: "f2"))
        #expect(seen.held(r.mac) == nil)
        SideFlips.shared.hold(r.mac.path)
        defer { SideFlips.shared.end(r.mac.path) }
        #expect(seen.held(r.mac) == MacSides.switching)
    }

    @Test func aChatHereWaitsWhileThePairStillCatchesUpUnlessThatIsPaused() throws {
        let r = try Rig()
        defer { r.finish() }
        let seen = MacSides.shared
        seen.use(r.root.appendingPathComponent("hosts"))
        defer { seen.use(HostCache.root()) }
        SyncPairList.shared.pair(mac: r.mac, alias: "mybox", box: "/home/me/app")
        defer { SyncPairList.shared.unpair(alias: "mybox", box: "/home/me/app") }
        seen.heard("mybox", "/home/me/app", WindowSide(host: "mac", gen: 2, op: "f2"))
        #expect(seen.held(r.mac) == nil)
        let pair = try #require(SyncPairs.pair(alias: "mybox", box: "/home/me/app"))
        let cache = r.root.appendingPathComponent("cache")
        let connection = HostConnection(alias: "mybox", cache: HostCache(alias: "mybox", root: cache)) { HistoryRenameTests.Silent() }
        let sync = try #require(HostSync(
            pair: pair, connection: connection, box: SyncBox.via("/usr/bin/false", alias: "mybox", base: nil), root: cache,
            defaults: UserDefaults(suiteName: "kore-flips-\(UUID().uuidString)")!))
        sync.start()
        defer { sync.stop() }
        let line = "Catching up with \(NodeNames.name("mybox")) · wait for it, or Pause it"
        #expect(sync.catchingUp && sync.unsettled > 0 && seen.held(r.mac) == line)
        #expect(seen.held(r.mac.appendingPathComponent("src")) == line)
        let chat = Chat(provider: .claude, folder: r.mac)
        var said: String?
        let sent = chat.sendFromLink("hi", done: { if case .failure(let error) = $0 { said = "\(error)" } })
        #expect(!sent)
        #expect(said == line)
        #expect(sync.pause() && seen.held(r.mac) == nil)
        sync.go()
        #expect(seen.held(r.mac) == line)
        sync.stop()
        #expect(seen.held(r.mac) == nil)
    }

    @Test func editsAreFrozenForTheWholeFlipAndOneThatWontSaveLateStopsItBeforeTheCommit() async throws {
        let r = try Rig()
        defer { r.finish() }
        let document = try await edited(r, "notes.txt")
        defer { document.closeAutoSave() }
        let local = Workspace(folder: r.mac, restore: false)
        let (chat, file) = (r.localTab(Self.mine, "Mine"), ChatTab())
        file.file = document
        local.tabs = [chat, file]
        var saves = 0
        WindowFlipping.saving = { _ in
            saves += 1
            return saves == 1
        }
        var frozen: [Bool] = []
        let stage = WindowFlipping.steps.stageThere
        WindowFlipping.steps.stageThere = { connection, flip, at in
            frozen.append(document.frozen)
            return await stage(connection, flip, at)
        }
        await r.run(r.toBox(local))
        #expect(saves == 2 && frozen == [true] && !document.frozen)
        #expect(!r.box.calls.contains("side.commit") && r.box.calls.last == "side.abort")
        #expect(SideFlips.shared.lines[r.mac.path] == "Couldn't save “notes.txt” · not switched")
        #expect(local.tabs.compactMap { $0.chat?.sessionId } == [Self.mine])
    }

    @Test func aBoxWindowWithAnEditStillUnsavedStaysOpenAndSaysSo() async throws {
        let r = try Rig()
        defer { r.finish() }
        let document = try await edited(r, "draft.md")
        defer { document.closeAutoSave() }
        let window = Workspace(folder: r.binding.folderURL, restore: false, box: r.binding)
        let file = ChatTab()
        file.file = document
        window.tabs = [r.boxTab("c1", "Plan"), file]
        WindowFlipping.saving = { _ in true }
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan")]))
        #expect(r.box.installed == ["c1"] && r.journal.all.isEmpty)
        #expect(SideFlips.shared.lines[r.mac.path] == "“draft.md” isn't saved · its window stays open")
    }

    @Test func aWindowOpenInsideThePairStopsTheFlipBeforeTheBoxIsAsked() async throws {
        let r = try Rig()
        defer { r.finish() }
        let sub = r.mac.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let inner = Workspace(folder: sub, restore: false)
        let local = Workspace(folder: r.mac, restore: false)
        local.tabs = [r.localTab(Self.mine, "Mine")]
        await r.run(r.toBox(local))
        #expect(r.box.calls.isEmpty && local.tabs.count == 1)
        #expect(SideFlips.shared.lines[r.mac.path] == "Close “web” first · it's inside this window's folder")
        withExtendedLifetime(inner) {}
    }

    @Test func aFlipStuckAfterItsCommitTurnsBackWholeWhenSwitchedBack() async throws {
        let r = try Rig()
        defer { r.finish() }
        let here = Workspace(folder: r.mac, restore: false)
        defer { withExtendedLifetime(here) {} }
        r.box.failInstall = "c2"
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan"), FlipChat(from: "c2", provider: "codex", title: "Fix")]))
        let stuck = try #require(r.journal.flip(mac: r.mac.path))
        #expect(stuck.stage == .committed && r.box.side.host == "mac")
        #expect(SideFlips.shared.lines[r.mac.path] == "Finishing the switch · Lost · switch back to undo")
        WindowFlipping.journal = r.journal
        await WindowFlipping.turnBack(stuck, r.binding.connection)
        #expect(r.box.calls.contains("reclaim c2") && !r.box.calls.contains("reclaim c1"))
        #expect(r.box.sent == [String(r.session("c1").prefix(4))] && r.box.side.onBox && r.box.side.gen == 2)
        #expect(r.journal.all.isEmpty && r.opened == ["b-" + r.session("c1").prefix(4)])
    }

    @Test func aTurnStoppedOnAQuestionIsAskedAgainNotToldContinue() async throws {
        let r = try Rig()
        defer { r.finish() }
        let here = Workspace(folder: r.mac, restore: false)
        defer { withExtendedLifetime(here) {} }
        r.box.running = ["c1", "c2"]
        r.box.asking = ["c2"]
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan"), FlipChat(from: "c2", provider: "codex", title: "Fix")]))
        #expect(r.box.texts == ["Continue", WindowFlipping.reask])

        let back = try Rig()
        defer { back.finish() }
        let local = Workspace(folder: back.mac, restore: false)
        let (a, b) = (back.localTab(Self.mine, "Mine"), back.localTab(Self.yours, "Yours"))
        local.tabs = [a, b]
        b.chat?.approvals.offerImplementPlan = true
        WindowFlipping.busy = { $0.approvals.ask != nil }
        await back.run(back.toBox(local))
        #expect(back.box.texts == [WindowFlipping.reask] && back.box.resumed.map(\.0) == ["b-b222"])
    }

    @Test func aContinueHereThatIsRefusedStaysOwedUntilTheChatTakesIt() async throws {
        let r = try Rig()
        defer { r.finish() }
        let here = Workspace(folder: r.mac, restore: false)
        defer { withExtendedLifetime(here) {} }
        r.box.running = ["c2"]
        Workspace.resumeLanded = { _, _ in false }
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan"), FlipChat(from: "c2", provider: "codex", title: "Fix")]))
        let owed = try #require(r.journal.flip(mac: r.mac.path))
        #expect(owed.landed == true && owed.chats.first { $0.from == "c2" }?.resumed != true)
        WindowFlipping.journal = r.journal
        WindowFlipping.resumed(session: r.session("c2"))
        #expect(r.journal.all.isEmpty)
    }

    @Test func aChatWithAPictureInItsDraftStopsAFlipToTheBoxNamingIt() throws {
        let r = try Rig()
        defer { r.finish() }
        let local = Workspace(folder: r.mac, restore: false)
        let tab = r.localTab(Self.mine, "Mine")
        local.tabs = [tab]
        #expect(WindowFlipping.blocked(local) == nil)
        tab.chat?.attachments = [Attachment(url: r.mac.appendingPathComponent("shot.png"))]
        #expect(WindowFlipping.blocked(local) == "“Mine” has a picture in its draft · send or remove it first")
    }

    @Test func aFlipWithoutRoomForTheChatsIsRefusedBeforeAnythingStops() async throws {
        let r = try Rig()
        defer { r.finish() }
        let free = SideFlips.shared.free
        defer { SideFlips.shared.free = free }
        SideFlips.shared.free = { _ in 3_000_000_000 }
        WindowFlipping.steps.room = FlipSteps.live.room
        r.box.sessionBytes = 400_000_000
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan")]))
        #expect(r.box.calls == ["side.get"] && r.journal.all.isEmpty)
        #expect(SideFlips.shared.lines[r.mac.path]?.hasPrefix("The chats need 1.2 GB and this Mac has 3 GB free") == true)
    }

    @Test func toTheBoxSavesItsRecordBeforeStoppingAndAnUndoContinuesTheCutTurnInOrderAndGroups() async throws {
        let r = try Rig()
        defer { r.finish() }
        let local = Workspace(folder: r.mac, restore: false)
        let (a, b) = (r.localTab(Self.mine, "Mine"), r.localTab(Self.yours, "Yours"))
        local.tabs = [a, b]
        WindowFlipping.journal.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        await r.run(r.toBox(local, front: Self.yours))
        #expect(r.box.calls == ["side.get"] && local.tabs.compactMap { $0.chat?.sessionId } == [Self.mine, Self.yours])

        WindowFlipping.journal = WindowFlips(root: r.root.appendingPathComponent("hosts"))
        WindowFlipping.busy = { [weak a] in $0 === a?.chat }
        let work = TabGroup(name: "Work", color: .teal, folded: true)
        var groups = local.tabGroups
        groups.add(work)
        groups.set(a.id, to: work.id)
        local.tabGroups = groups
        r.box.failStage = Self.yours
        await r.run(r.toBox(local, front: Self.yours))
        #expect(local.tabs.compactMap { $0.chat?.sessionId } == [Self.mine, Self.yours])
        #expect(local.activeTab.chat?.sessionId == Self.yours && r.resumedHere == [Self.mine])
        let mine = try #require(local.tabs.first { $0.chat?.sessionId == Self.mine })
        let yours = try #require(local.tabs.first { $0.chat?.sessionId == Self.yours })
        #expect(local.tabGroups.group(of: mine.id) == work && local.tabGroups.group(of: yours.id) == nil)
    }

    @Test func aChatWithNothingToMoveIsNamedNotLostQuietly() async throws {
        let r = try Rig()
        defer { r.finish() }
        let here = Workspace(folder: r.mac, restore: false)
        defer { withExtendedLifetime(here) {} }
        r.box.gone = "c1"
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan"), FlipChat(from: "c2", provider: "codex", title: "Fix")]))
        #expect(r.box.installed == ["c2"] && r.journal.all.isEmpty)
        #expect(SideFlips.shared.lines[r.mac.path] == "“Plan” had nothing to move")
    }
}
