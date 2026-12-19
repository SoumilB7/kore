import AppKit
import Foundation
import HostClient
import KoreCore
import LinkProtocol
import Testing

@testable import KoreUI
@testable import src

@Suite("One flip moves the window's chats", .ownCeilings, .serialized) @MainActor
struct WindowFlipTests {
    @MainActor final class Box {
        var side = WindowSide()
        var chats: [String] = []
        var running: [String] = []
        var calls: [String] = []
        var failStage: String?
        var failInstall: String?
        var failCommit = false
        var commitAnyway = false
        var failSettle: String?
        var free: Int64?
        var installed: [String] = []
        var sent: [String] = []
        var resumed: [(String, String)] = []
        var texts: [String] = []
        var asking: [String] = []
        var sessionBytes: Int64?
        var gone: String?

        func answer(_ phase: SidePhase, _ flip: WindowFlip) -> MoveResult {
            calls.append("side." + phase.rawValue)
            switch phase {
            case .get: break
            case .prepare:
                if side.pending == nil {
                    side.pending = WindowSide.Pending(op: flip.id, to: flip.way == .toMac ? "mac" : WindowSide.box, at: 0, interrupted: running)
                    if !asking.isEmpty { side.pending?.asked = asking }
                }
            case .commit:
                if failCommit {
                    if commitAnyway, let pending = side.pending { side = WindowSide(host: pending.to, gen: side.gen + 1, op: flip.id) }
                    return MoveResult(id: "t", ok: false, code: .busy, message: "Lost")
                }
                if let pending = side.pending, pending.op == flip.id { side = WindowSide(host: pending.to, gen: side.gen + 1, op: flip.id) }
            case .abort:
                if side.pending?.op == flip.id { side.pending = nil }
            }
            var result = MoveResult(id: "t", ok: true)
            result.side = side
            result.chats = chats
            result.free = free
            result.sessionBytes = sessionBytes
            return result
        }
    }

    @MainActor final class Rig {
        let root: URL
        let mac: URL
        let store: MovedChats
        let binding: BoxBinding
        let box = Box()
        var resumedHere: [String] = []
        var opened: [String?] = []
        private var restore: () -> Void = {}

        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kore-flips-\(UUID().uuidString.prefix(6))")
            mac = root.appendingPathComponent("app")
            try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
            store = MovedChats(root: root.appendingPathComponent("hosts"))
            ChatPlaces.shared.use(store)
            let saved = (WindowFlipping.journal, WindowFlipping.busy, WindowFlipping.steps, Workspace.resumeLanded)
            let saving = WindowFlipping.saving
            let opens = (ChatMoving.openLocal, ChatMoving.openBox)
            WindowFlipping.journal = WindowFlips(root: root.appendingPathComponent("hosts"))
            WindowFlipping.busy = { _ in false }
            binding = BoxBinding(alias: "mybox", folder: "/home/me/app")
            let (box, store, mac) = (box, store, mac.path)
            var steps = FlipSteps.live
            steps.side = { _, phase, flip in box.answer(phase, flip) }
            steps.settle = { _, _, _ in
                box.calls.append("settle")
                return box.failSettle
            }
            steps.stageHere = { _, flip, at in
                let chat = flip.chats[at]
                box.calls.append("stage " + chat.from)
                if box.failStage == chat.from { return .failure(MoveFailure("disk full")) }
                if box.gone == chat.from { return .failure(MoveFailure("Nothing to move", .goneSession)) }
                let info = MoveInfo(
                    moveId: flip.moveId(at), chatId: chat.from, provider: chat.provider, sessionId: "5e5510\(chat.from)-0000-4000-8000-000000000000", folders: [],
                    root: "", files: [], gen: chat.gen, title: chat.title)
                return .success(
                    ChatMoves.Staged(info: info, chatId: chat.from, gen: chat.gen, boxFolder: flip.box, macFolder: flip.mac, ready: URL(fileURLWithPath: "/nowhere"), files: []))
            }
            steps.installHere = { _, staged in
                box.calls.append("install " + staged.chatId)
                if box.failInstall == staged.chatId { return .failure(MoveFailure("Lost")) }
                box.installed.append(staged.chatId)
                let session = staged.info.sessionId
                store.keep(
                    MovedChat(alias: "mybox", boxChat: staged.chatId, boxFolder: "/home/me/app", macFolder: mac, provider: staged.info.provider, session: session, gen: 1, title: staged.info.title))
                return .success(FlipLanded(session: session, title: staged.info.title, settings: ChatSettings()))
            }
            steps.unstageHere = { _, flip, at in box.calls.append("unstage " + flip.chats[at].from) }
            steps.stageThere = { _, flip, at in
                box.calls.append("stage " + flip.chats[at].from.prefix(4))
                return box.failStage == flip.chats[at].from ? .failure(MoveFailure("disk full")) : .success(())
            }
            steps.finishThere = { _, flip, at, _ in
                box.sent.append(String(flip.chats[at].from.prefix(4)))
                return .success("b-" + flip.chats[at].from.prefix(4))
            }
            steps.unstageThere = { _, flip, at in box.calls.append("unstage " + flip.chats[at].from.prefix(4)) }
            steps.resumeThere = { _, id, continuation, text in
                box.resumed.append((id, continuation))
                box.texts.append(text)
                return true
            }
            steps.reclaimThere = { _, flip, at in
                box.calls.append("reclaim " + flip.chats[at].from)
                return true
            }
            steps.room = { _, _, _ in nil }
            WindowFlipping.steps = steps
            Workspace.resumeLanded = { [unowned self] chat, text in
                resumedHere.append(chat.sessionId ?? "")
                box.texts.append(text)
                return true
            }
            ChatMoving.openLocal = { _ in }
            ChatMoving.openBox = { [unowned self] _, id in opened.append(id) }
            restore = {
                (WindowFlipping.journal, WindowFlipping.busy, WindowFlipping.steps, Workspace.resumeLanded) = saved
                (ChatMoving.openLocal, ChatMoving.openBox) = opens
                WindowFlipping.saving = saving
            }
        }

        func finish() {
            restore()
            ChatPlaces.shared.use(MovedChats(root: root.appendingPathComponent("gone")))
            SideFlips.shared.note(mac.path, nil)
            try? FileManager.default.removeItem(at: root)
        }

        var journal: WindowFlips { WindowFlips(root: root.appendingPathComponent("hosts")) }

        func session(_ id: String) -> String { "5e5510\(id)-0000-4000-8000-000000000000" }

        func boxTab(_ id: String, _ title: String, provider: Provider = .claude) -> ChatTab {
            let tab = ChatTab()
            tab.chat = Chat(
                provider: provider, folder: binding.folderURL, modeMemory: ModeMemory(defaults: nil), compactMemory: AutoCompactMemory(defaults: nil),
                services: BoxChatServices(binding: binding, chatId: id))
            tab.chat?.adoptName(title)
            return tab
        }

        func localTab(_ session: String, _ title: String, provider: Provider = .claude) -> ChatTab {
            let tab = ChatTab()
            let chat = Chat(provider: provider, folder: mac, modeMemory: ModeMemory(defaults: nil), compactMemory: AutoCompactMemory(defaults: nil))
            chat.status.apply(.sessionIdentified(session))
            chat.status.apply(.userMessage(text: title, attachments: []))
            chat.adoptName(title)
            tab.chat = chat
            return tab
        }

        func toMac(_ chats: [FlipChat], front: String? = nil) -> WindowFlip {
            box.chats = chats.map(\.from)
            return WindowFlip(way: .toMac, alias: "mybox", box: "/home/me/app", mac: mac.path, chats: chats, front: front)
        }

        func toBox(_ local: Workspace, front: String? = nil) -> WindowFlip {
            WindowFlip(way: .toBox, alias: "mybox", box: "/home/me/app", mac: mac.path, chats: WindowFlipping.grouped(WindowFlipping.localChats(local.tabs), in: local), front: front)
        }

        func run(_ flip: WindowFlip) async {
            await WindowFlipping.run(flip, pair: SyncPair(mac: mac.path, alias: "mybox", box: "/home/me/app"), connection: binding.connection)
        }
    }

    @Test func theWindowsChatsAreTakenOnceEach() throws {
        let r = try Rig()
        defer { r.finish() }
        let (one, two) = ("t1-\(UUID().uuidString.prefix(8))", "t2-\(UUID().uuidString.prefix(8))")
        let (plan, fix, again) = (r.boxTab(one, "Plan"), r.boxTab(two, "Fix", provider: .codex), r.boxTab(one, "Plan"))
        let fresh = ChatTab()
        fresh.chat = r.binding.newChat(.claude)
        #expect(WindowFlipping.boxChats([plan, fix, again, fresh]).map(\.from) == [one, two])
        let (a, b, empty) = (r.localTab("a1110000-0000-4000-8000-000000000000", "Mine"), r.localTab("b2220000-0000-4000-8000-000000000000", "Yours"), ChatTab())
        empty.chat = Chat(provider: .claude, folder: r.mac)
        #expect(WindowFlipping.localChats([a, b, empty, plan]).map(\.title) == ["Mine", "Yours"])
    }

    @Test func toThisMacStopsThereCopiesEverySyncsCommitsThenInstallsAndCarriesOnOnlyTheInterruptedTurn() async throws {
        let r = try Rig()
        defer { r.finish() }
        let local = Workspace(folder: r.mac, restore: false)
        r.box.running = ["c2"]
        let flip = r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan"), FlipChat(from: "c2", provider: "codex", title: "Fix")], front: "c2")
        r.box.chats = ["c1", "c2", "c3"]
        await r.run(flip)
        #expect(r.box.calls == ["side.get", "side.prepare", "stage c1", "stage c2", "stage c3", "settle", "side.commit", "install c1", "install c2", "install c3"])
        #expect(local.tabs.compactMap { $0.chat?.sessionId } == [r.session("c1"), r.session("c2"), r.session("c3")])
        #expect(local.activeTab.chat?.sessionId == r.session("c2"))
        #expect(r.resumedHere == [r.session("c2")])
        #expect(r.box.side.host == "mac" && r.box.side.gen == 1)
        #expect(r.journal.all.isEmpty)
    }

    @Test(arguments: ["c1", "c2"]) func aCopyThatFailsUndoesTheWholeFlipBeforeAnythingRunsHere(_ failing: String) async throws {
        let r = try Rig()
        defer { r.finish() }
        let local = Workspace(folder: r.mac, restore: false)
        r.box.failStage = failing
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan"), FlipChat(from: "c2", provider: "claude", title: "Fix")]))
        #expect(!r.box.calls.contains("side.commit") && r.box.calls.contains("side.abort"))
        #expect(r.box.calls.contains("unstage c1") && r.box.calls.contains("unstage c2"))
        #expect(r.box.installed.isEmpty && !local.tabs.contains { $0.chat?.sessionId != nil })
        #expect(r.box.side.pending == nil && r.box.side.onBox)
        #expect(SideFlips.shared.lines[r.mac.path]?.hasSuffix("disk full · not switched") == true)
        #expect(r.journal.all.isEmpty)
    }

    @Test func aFolderStillSyncingUndoesTheFlip() async throws {
        let r = try Rig()
        defer { r.finish() }
        r.box.failSettle = "mybox is still syncing · not switched"
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan")]))
        #expect(r.box.calls.suffix(3) == ["settle", "unstage c1", "side.abort"] && r.box.side.onBox)
        #expect(SideFlips.shared.lines[r.mac.path] == "mybox is still syncing · not switched")
    }

    @Test func aLostCommitReplyIsCheckedAndFinishesForwardWhenTheBoxCommitted() async throws {
        let r = try Rig()
        defer { r.finish() }
        _ = Workspace(folder: r.mac, restore: false)
        (r.box.failCommit, r.box.commitAnyway) = (true, true)
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan")]))
        #expect(r.box.calls.suffix(3) == ["side.commit", "side.get", "install c1"])
        #expect(r.box.installed == ["c1"] && r.journal.all.isEmpty)
    }

    @Test func aRefusedCommitTheBoxNeverMadeUndoes() async throws {
        let r = try Rig()
        defer { r.finish() }
        r.box.failCommit = true
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan")]))
        #expect(r.box.calls.suffix(4) == ["side.commit", "side.get", "unstage c1", "side.abort"])
        #expect(r.box.installed.isEmpty && r.box.side.onBox && r.journal.all.isEmpty)
    }

    @Test func aFlipCutShortAfterTheCommitFinishesWithoutInstallingOrCarryingOnTwice() async throws {
        let r = try Rig()
        defer { r.finish() }
        let local = Workspace(folder: r.mac, restore: false)
        r.box.running = ["c1", "c2"]
        r.box.failInstall = "c2"
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan"), FlipChat(from: "c2", provider: "claude", title: "Fix")]))
        let kept = try #require(r.journal.flip(mac: r.mac.path))
        #expect(kept.stage == .committed && kept.chats.map(\.moved) == [true, false])
        #expect(local.tabs.compactMap { $0.chat?.sessionId }.isEmpty && r.resumedHere.isEmpty)
        r.box.failInstall = nil
        r.box.calls = []
        await r.run(kept)
        #expect(r.box.calls == ["side.get", "install c2"])
        #expect(r.box.installed == ["c1", "c2"])
        #expect(local.tabs.compactMap { $0.chat?.sessionId } == [r.session("c1"), r.session("c2")])
        #expect(r.resumedHere == [r.session("c1"), r.session("c2")])
        #expect(r.journal.all.isEmpty)
    }

    @Test func aFlipCutShortBeforeTheCommitCarriesOnOnlyIfTheBoxStillHoldsItsSwitch() async throws {
        let r = try Rig()
        defer { r.finish() }
        var flip = r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan")])
        flip.stage = .prepared
        r.box.side.pending = WindowSide.Pending(op: flip.id, to: "mac", at: 0)
        await r.run(flip)
        #expect(r.box.calls == ["side.get", "stage c1", "settle", "side.commit", "install c1"])

        let s = try Rig()
        defer { s.finish() }
        var lost = s.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan")])
        lost.stage = .prepared
        await s.run(lost)
        #expect(s.box.calls == ["side.get", "unstage c1"] && s.box.installed.isEmpty && s.journal.all.isEmpty)
    }

    @Test func nothingIsAskedOfTheBoxWhenThisMacCantSaveTheSwitch() async throws {
        let r = try Rig()
        defer { r.finish() }
        WindowFlipping.journal.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan")]))
        #expect(r.box.calls == ["side.get"])
        #expect(SideFlips.shared.lines[r.mac.path] == "This Mac couldn't save the switch · not switched")
    }

    @Test func toTheBoxStopsEverythingHereCopiesCommitsAndCarriesOnTheInterruptedTurnThere() async throws {
        let r = try Rig()
        defer { r.finish() }
        let local = Workspace(folder: r.mac, restore: false)
        let (a, b) = (r.localTab("a1110000-0000-4000-8000-000000000000", "Mine"), r.localTab("b2220000-0000-4000-8000-000000000000", "Yours", provider: .codex))
        local.tabs = [a, b]
        local.select(a)
        WindowFlipping.busy = { $0 === a.chat }
        let flip = r.toBox(local, front: a.chat?.sessionId)
        await r.run(flip)
        #expect(!local.tabs.contains { $0.chat?.sessionId != nil })
        #expect(r.box.calls == ["side.get", "side.prepare", "stage a111", "stage b222", "settle", "side.commit"])
        #expect(r.box.sent == ["a111", "b222"] && r.opened == ["b-b222", "b-a111"])
        #expect(r.box.resumed.map(\.0) == ["b-a111"] && r.box.resumed.first?.1 == flip.moveId(0))
        #expect(r.box.side.onBox && r.box.side.gen == 1 && r.journal.all.isEmpty)
    }

    @Test func aChatFlippedHereKeepsWhoItsMessagesCameFrom() async throws {
        let r = try Rig()
        let kept = ArsenalRecords.root.value
        defer {
            ArsenalRecords.root.value = kept
            r.finish()
        }
        ArsenalRecords.root.value = r.root.appendingPathComponent("arsenal")
        let lead = MessageSender(kind: .chat, key: "lead-session", name: "Kore-main", short: "10ea5a9b")
        var record = ArsenalRecord()
        record.messages = [ArsenalRecord.Message(ids: ["m1"], sender: lead, text: "go on")]
        ArsenalRecords.write(record, key: "c1")
        _ = Workspace(folder: r.mac, restore: false)
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan")]))
        #expect(ArsenalRecords.read(r.session("c1"))?.messages.map(\.sender) == [lead])
    }

    @Test func aBoxShortOnDiskIsRefusedBeforeAnythingStops() async throws {
        let r = try Rig()
        defer { r.finish() }
        r.box.free = 1_000_000
        await r.run(r.toMac([FlipChat(from: "c1", provider: "claude", title: "Plan")]))
        #expect(r.box.calls == ["side.get"] && r.box.side.pending == nil && r.journal.all.isEmpty)
        #expect(SideFlips.shared.lines[r.mac.path]?.hasSuffix("free on mybox · not switched") == true)
    }

    @Test func anEditThatWontSaveIsNamedAndNothingStops() async throws {
        let r = try Rig()
        defer { r.finish() }
        let url = r.mac.appendingPathComponent("notes.txt")
        try Data("first\n".utf8).write(to: url)
        let manual = FileAutoSave(defaults: nil)
        manual.isEnabled = false
        let document = FileDocument(url: url, autoSave: manual)
        document.load()
        await document.pendingRead?.value
        document.storage.replaceCharacters(in: NSRange(location: 0, length: document.storage.length), with: "second\n")
        document.edited()
        defer { document.closeAutoSave() }
        let local = Workspace(folder: r.mac, restore: false)
        let (chat, file) = (r.localTab("a1110000-0000-4000-8000-000000000000", "Mine"), ChatTab())
        file.file = document
        local.tabs = [chat, file]
        var tried: [String] = []
        WindowFlipping.saving = { tried.append($0.name); return false }
        await r.run(r.toBox(local))
        #expect(tried == ["notes.txt"] && r.box.calls == ["side.get"])
        #expect(local.tabs.compactMap { $0.chat?.sessionId } == ["a1110000-0000-4000-8000-000000000000"])
        #expect(SideFlips.shared.lines[r.mac.path] == "Couldn't save “notes.txt” · not switched")
    }

    @Test func toTheBoxUndoneReopensTheChatsHere() async throws {
        let r = try Rig()
        defer { r.finish() }
        let local = Workspace(folder: r.mac, restore: false)
        local.tabs = [r.localTab("a1110000-0000-4000-8000-000000000000", "Mine")]
        r.box.failStage = "a1110000-0000-4000-8000-000000000000"
        await r.run(r.toBox(local))
        #expect(local.tabs.compactMap { $0.chat?.sessionId } == ["a1110000-0000-4000-8000-000000000000"])
        #expect(r.box.calls.contains("side.abort") && r.opened.isEmpty && r.box.side.onBox)
    }

    @Test func theJournalKeepsOneFlipPerFolderAndSaysWhenItCantBeRead() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kore-flips-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = WindowFlips(root: root)
        try journal.keep(WindowFlip(way: .toMac, alias: "mybox", box: "/home/me/app", mac: "/Users/me/app", chats: []))
        let second = WindowFlip(way: .toBox, alias: "mybox", box: "/home/me/app", mac: "/Users/me/app", chats: [])
        try journal.keep(second)
        #expect(WindowFlips(root: root).all == [second])
        try journal.done(second.id)
        #expect(WindowFlips(root: root).all.isEmpty && !FileManager.default.fileExists(atPath: root.appendingPathComponent("flips.json").path))
        try Data("{".utf8).write(to: root.appendingPathComponent("flips.json"))
        #expect(WindowFlips(root: root).unreadable)
    }
}
