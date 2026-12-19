import Foundation
@testable import HostClient
import KoreCore
@testable import KoreHost
import LinkProtocol
@testable import src
import Testing

@MainActor
@Suite("switch: session files match and wait for commit", .serialized)
struct SwitchSessionTests {
    let base = ChatMoveTests()
    var session: String { ChatMoveTests.session }

    func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    func sameSizeEdit(_ url: URL) throws {
        var bytes = try Data(contentsOf: url)
        let at = bytes.firstIndex(of: UInt8(ascii: "l"))!
        bytes[at] = UInt8(ascii: "L")
        try bytes.write(to: url)
    }

    @Test func toTheMacNothingLandsBeforeCommitAndARetryInstallsOnce() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let boxFolder = SessionFiles.real(s.rig.folder.path), macFolder = SessionFiles.real(s.mac.path)
        let hc = try #require(s.rig.host.newChat(folder: s.rig.folder.path, provider: "claude", modelId: "haiku", title: "Repos", session: session))
        try base.write(ChatMoveTests.rows(boxFolder, count: 50), s.boxProjects.appendingPathComponent("\(session).jsonl"))
        let macFile = s.macProjects.appendingPathComponent("\(session).jsonl")
        try base.write(ChatMoveTests.rows(macFolder, count: 2), macFile)

        let staged = try await s.moves.stage(chatId: hc.id, gen: 0, boxFolder: s.rig.folder.path, macFolder: s.mac.path, moveId: "flip0001-0").get()
        #expect(text(macFile) == ChatMoveTests.rows(macFolder, count: 2), "the Mac's own copy is untouched before commit")
        #expect(text(staged.ready.appendingPathComponent("\(session).jsonl")) == ChatMoveTests.rows(macFolder, count: 50))

        try SessionFiles.replace(staged.files, from: staged.ready, into: s.macProjects)
        let first = try await s.moves.install(staged).get()
        let again = try await s.moves.install(staged).get()
        #expect(first.moved.gen == again.moved.gen && s.moves.store.all.filter { $0.session == session }.count == 1)
        #expect(text(macFile) == ChatMoveTests.rows(macFolder, count: 50), "the box's transcript, once")
    }

    @Test func aChatInASubfolderLandsUnderItsOwnFolderNotThePairs() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let boxWeb = s.rig.folder.appendingPathComponent("web"), macWeb = s.mac.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: boxWeb, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: macWeb, withIntermediateDirectories: true)
        let web = try #require(s.rig.host.addFolder(boxWeb.path))
        let hc = try #require(s.rig.host.newChat(folder: web, provider: "claude", modelId: "haiku", title: "Web", session: session))
        let boxProjects = s.rig.root.appendingPathComponent("boxclaude/projects").appendingPathComponent(ClaudeHistory.projectKey(for: boxWeb))
        try base.write(ChatMoveTests.rows(SessionFiles.real(boxWeb.path), count: 6), boxProjects.appendingPathComponent("\(session).jsonl"))

        let staged = try await s.moves.stage(chatId: hc.id, gen: 0, boxFolder: s.rig.folder.path, macFolder: s.mac.path, moveId: "flip0012-0").get()
        #expect(staged.boxFolder == boxWeb.path && staged.macFolder == macWeb.path)
        #expect(text(staged.ready.appendingPathComponent("\(session).jsonl")) == ChatMoveTests.rows(SessionFiles.real(macWeb.path), count: 6))
        let brought = try await s.moves.install(staged).get()
        #expect(brought.moved.boxFolder == boxWeb.path && brought.moved.macFolder == macWeb.path)
        let macProjects = s.rig.root.appendingPathComponent("macclaude/projects")
        #expect(text(macProjects.appendingPathComponent(ClaudeHistory.projectKey(for: macWeb)).appendingPathComponent("\(session).jsonl")) != nil)
        #expect(text(s.macProjects.appendingPathComponent("\(session).jsonl")) == nil, "not under the pair's own folder")
    }

    @Test func toTheMacASameSizeChangeAfterStopIsRefused() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let boxFolder = SessionFiles.real(s.rig.folder.path)
        let hc = try #require(s.rig.host.newChat(folder: s.rig.folder.path, provider: "claude", modelId: "haiku", title: "Repos", session: session))
        let boxFile = s.boxProjects.appendingPathComponent("\(session).jsonl")
        try base.write(ChatMoveTests.rows(boxFolder, count: 50), boxFile)
        var moves = s.moves
        moves.progress = { [self] _, _ in try? sameSizeEdit(boxFile) }
        let result = await moves.stage(chatId: hc.id, gen: 0, boxFolder: s.rig.folder.path, macFolder: s.mac.path, moveId: "flip0002-0")
        guard case .failure(let failure) = result else { Issue.record("a copy that differs from the box's after stop was staged"); return }
        #expect(failure.line == ChatMoves.changedLine)
        #expect(!FileManager.default.fileExists(atPath: s.macProjects.appendingPathComponent("\(session).jsonl").path))
    }

    @Test func toTheBoxNothingLandsBeforeCommitAndAChangedCopyIsRefused() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let boxFolder = SessionFiles.real(s.rig.folder.path), macFolder = SessionFiles.real(s.mac.path)
        let hc = try #require(s.rig.host.newChat(folder: s.rig.folder.path, provider: "claude", modelId: "haiku", title: "Repos", session: session))
        let boxFile = s.boxProjects.appendingPathComponent("\(session).jsonl")
        try base.write(ChatMoveTests.rows(boxFolder, count: 20), boxFile)
        let moved = try await s.moves.bring(chatId: hc.id, gen: 0, boxFolder: s.rig.folder.path, pair: s.pair).get().moved
        let macFile = s.macProjects.appendingPathComponent("\(session).jsonl")
        try base.write(ChatMoveTests.rows(macFolder, count: 3, from: 20), macFile, append: true)

        let staged = try await s.moves.stageSend(moved, moveId: "flip0003-0").get()
        #expect(text(boxFile) == ChatMoveTests.rows(boxFolder, count: 20), "the box's file waits for commit")
        try sameSizeEdit(s.rig.host.staging.appendingPathComponent("flip0003-0/\(session).jsonl"))
        let refused = await s.moves.finishSend(staged, title: "Repos", settings: ChatSettings(modelId: "haiku"), mirrored: nil)
        guard case .failure(let failure) = refused else { Issue.record("a changed copy was placed on the box"); return }
        #expect(failure.line.contains("changed while it copied"))
        #expect(text(boxFile) == ChatMoveTests.rows(boxFolder, count: 20) && hc.isReplica)
    }

    func scratch(_ name: String) -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(6))") }

    @Test func aReplaceThatFailsPutsEveryFileBackAndARepeatFinishes() throws {
        let root = scratch("ksf")
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = root.appendingPathComponent("staging/m1"), into = root.appendingPathComponent("cli")
        for (folder, name, body) in [(ready, "a.jsonl", "new a"), (into, "a.jsonl", "old a"), (into, "s/b.jsonl", "old b")] {
            try base.write(body, folder.appendingPathComponent(name))
        }
        #expect(throws: (any Error).self) { try SessionFiles.replace(["a.jsonl", "s/b.jsonl"], from: ready, into: into) }
        #expect(text(into.appendingPathComponent("a.jsonl")) == "old a" && text(into.appendingPathComponent("s/b.jsonl")) == "old b")
        #expect(!FileManager.default.fileExists(atPath: SessionFiles.before(ready).path))

        try base.write("new b", ready.appendingPathComponent("s/b.jsonl"))
        try SessionFiles.replace(["a.jsonl", "s/b.jsonl"], from: ready, into: into)
        #expect(text(into.appendingPathComponent("a.jsonl")) == "new a" && text(into.appendingPathComponent("s/b.jsonl")) == "new b")
        #expect(text(ready.appendingPathComponent("a.jsonl")) == "new a", "the ready copy stays until the move is kept")
    }

    @Test func row16ACrashAfterReplaceIsUndoneAndTheOriginalsSurviveARetry() throws {
        let root = scratch("ksr")
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = root.appendingPathComponent("staging/m2"), into = root.appendingPathComponent("cli")
        for (folder, name, body) in [(ready, "a.jsonl", "new a"), (ready, "s/c.jsonl", "new c"), (into, "a.jsonl", "old a")] {
            try base.write(body, folder.appendingPathComponent(name))
        }
        try SessionFiles.replace(["a.jsonl", "s/c.jsonl"], from: ready, into: into)
        try base.write("half", into.appendingPathComponent("a.jsonl"))
        try base.write("newer a", ready.appendingPathComponent("a.jsonl"))
        try SessionFiles.replace(["a.jsonl", "s/c.jsonl"], from: ready, into: into)
        #expect(text(into.appendingPathComponent("a.jsonl")) == "newer a", "a retry puts the originals back, then places again")

        try SessionFiles.restore(ready)
        #expect(text(into.appendingPathComponent("a.jsonl")) == "old a", "the first run's originals, not the half copy")
        #expect(!FileManager.default.fileExists(atPath: into.appendingPathComponent("s/c.jsonl").path), "a file the replace added goes")
        #expect(!FileManager.default.fileExists(atPath: SessionFiles.before(ready).path))

        try SessionFiles.replace(["a.jsonl", "s/c.jsonl"], from: ready, into: into)
        SessionFiles.settle(ready)
        try SessionFiles.restore(ready)
        #expect(text(into.appendingPathComponent("a.jsonl")) == "newer a" && text(into.appendingPathComponent("s/c.jsonl")) == "new c", "settled stays")
    }

    @Test func row16AMoveAcrossVolumesFallsBackToACopy() throws {
        let root = scratch("ksx")
        defer { try? FileManager.default.removeItem(at: root) }
        let from = root.appendingPathComponent("a/x.jsonl"), to = root.appendingPathComponent("b/c/x.jsonl")
        try base.write("rows", from)
        try SessionFiles.shift(from, to: to, renamed: { _, _ in EXDEV })
        #expect(text(to) == "rows" && !FileManager.default.fileExists(atPath: from.path))
        try base.write("other", from)
        #expect(throws: (any Error).self) { try SessionFiles.shift(from, to: to, renamed: { _, _ in EACCES }) }
        #expect(text(from) == "other" && text(to) == "rows")
    }

    @Test func row16OnlyAWholeLastRowCounts() throws {
        let root = scratch("ksl")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("s.jsonl")
        let row = #"{"type":"user","n":1}"#
        for (body, whole) in [
            (row + "\n" + row + "\n", true), (row + "\n" + row + "\n\n", true), (row, true), (row + "\n" + #"{"type":"us"#, false), ("", false),
            (row + "\n" + #"{"big":""# + String(repeating: "x", count: 300_000) + "\"}\n", true),
        ] {
            try base.write(body, file)
            #expect(SessionFiles.lastRowParses(file) == whole, "\(body.prefix(40))")
        }
        #expect(!SessionFiles.intact(root, ["sub/only.jsonl"], provider: "claude"), "no main file")
        #expect(!SessionFiles.lastRowParses(root.appendingPathComponent("missing.jsonl")))
    }

    @Test func row16ATornLastRowOnTheBoxIsNotStaged() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let boxFolder = SessionFiles.real(s.rig.folder.path)
        let hc = try #require(s.rig.host.newChat(folder: s.rig.folder.path, provider: "claude", modelId: "haiku", title: "Repos", session: session))
        try base.write(ChatMoveTests.rows(boxFolder, count: 5) + #"{"type":"assist"#, s.boxProjects.appendingPathComponent("\(session).jsonl"))
        let result = await s.moves.stage(chatId: hc.id, gen: 0, boxFolder: s.rig.folder.path, macFolder: s.mac.path, moveId: "flip0004-0")
        guard case .failure(let failure) = result else { Issue.record("a torn transcript was staged"); return }
        #expect(failure.line == ChatMoves.torn)
    }

    @Test func row16AMoveTheMacCantSaveKeepsItsOwnCopyAndARetryFinishes() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let boxFolder = SessionFiles.real(s.rig.folder.path), macFolder = SessionFiles.real(s.mac.path)
        let hc = try #require(s.rig.host.newChat(folder: s.rig.folder.path, provider: "claude", modelId: "haiku", title: "Repos", session: session))
        try base.write(ChatMoveTests.rows(boxFolder, count: 10), s.boxProjects.appendingPathComponent("\(session).jsonl"))
        let macFile = s.macProjects.appendingPathComponent("\(session).jsonl")
        try base.write(ChatMoveTests.rows(macFolder, count: 2), macFile)
        let staged = try await s.moves.stage(chatId: hc.id, gen: 0, boxFolder: s.rig.folder.path, macFolder: s.mac.path, moveId: "flip0005-0").get()

        let blocked = s.rig.root.appendingPathComponent("blocked")
        try base.write("a file, not a folder", blocked)
        s.moves.store.use(blocked)
        let refused = await s.moves.install(staged)
        guard case .failure(let failure) = refused else { Issue.record("a move the Mac couldn't save was kept"); return }
        #expect(failure.line == "Couldn't save the move here")
        #expect(text(macFile) == ChatMoveTests.rows(macFolder, count: 2), "the Mac's own copy is back")

        s.moves.store.use(s.rig.root.appendingPathComponent("cache"))
        _ = try await s.moves.install(staged).get()
        #expect(text(macFile) == ChatMoveTests.rows(macFolder, count: 10))
        #expect(!FileManager.default.fileExists(atPath: SessionFiles.before(staged.ready).path), "the originals go once the owner is saved")
    }

    final class Failing { var on = false }

    @Test func row16AHandoverTheBoxCantSaveKeepsItsOwnCopy() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let boxFolder = SessionFiles.real(s.rig.folder.path), macFolder = SessionFiles.real(s.mac.path)
        let hc = try #require(s.rig.host.newChat(folder: s.rig.folder.path, provider: "claude", modelId: "haiku", title: "Repos", session: session))
        let boxFile = s.boxProjects.appendingPathComponent("\(session).jsonl")
        try base.write(ChatMoveTests.rows(boxFolder, count: 20), boxFile)
        let moved = try await s.moves.bring(chatId: hc.id, gen: 0, boxFolder: s.rig.folder.path, pair: s.pair).get().moved
        try base.write(ChatMoveTests.rows(macFolder, count: 3, from: 20), s.macProjects.appendingPathComponent("\(session).jsonl"), append: true)
        let staged = try await s.moves.stageSend(moved, moveId: "flip0006-0").get()

        let write = HostChat.write
        defer { HostChat.write = write }
        let failing = Failing()
        HostChat.write = { data, url in
            if failing.on, url.lastPathComponent == "meta.json", url.path.contains(s.rig.root.lastPathComponent) { throw CocoaError(.fileWriteNoPermission) }
            try write(data, url)
        }
        failing.on = true
        let refused = await s.moves.finishSend(staged, title: "Repos", settings: ChatSettings(modelId: "haiku"), mirrored: nil)
        guard case .failure = refused else { Issue.record("the box placed a session it couldn't hand over"); return }
        #expect(text(boxFile) == ChatMoveTests.rows(boxFolder, count: 20), "the box's originals are back")

        failing.on = false
        _ = try await s.moves.finishSend(staged, title: "Repos", settings: ChatSettings(modelId: "haiku"), mirrored: nil).get()
        #expect(text(boxFile) == ChatMoveTests.rows(boxFolder, count: 23))
    }

    @Test func c11ABringTheBoxRefusesLeavesTheMacCopy() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let boxFolder = SessionFiles.real(s.rig.folder.path), macFolder = SessionFiles.real(s.mac.path)
        let hc = try #require(s.rig.host.newChat(folder: s.rig.folder.path, provider: "claude", modelId: "haiku", title: "Repos", session: session))
        try base.write(ChatMoveTests.rows(boxFolder, count: 30), s.boxProjects.appendingPathComponent("\(session).jsonl"))
        let macFile = s.macProjects.appendingPathComponent("\(session).jsonl")
        try base.write(ChatMoveTests.rows(macFolder, count: 2), macFile)
        var moves = s.moves
        moves.progress = { [host = s.rig.host] _, _ in _ = host.unfreeze(hc) }
        let result = await moves.bring(chatId: hc.id, gen: 0, boxFolder: s.rig.folder.path, pair: s.pair)
        guard case .failure = result else { Issue.record("a bring the box didn't hand over landed"); return }
        #expect(text(macFile) == ChatMoveTests.rows(macFolder, count: 2), "nothing lands before commit")
        #expect(hc.record.owner?.onBox != false && s.moves.store.all.isEmpty)
    }

    @Test func row16OnLaunchAnAbandonedSwitchPutsTheOriginalsBack() throws {
        let root = scratch("ksv")
        defer { try? FileManager.default.removeItem(at: root) }
        let hosts = root.appendingPathComponent("hosts"), into = root.appendingPathComponent("cli")
        let left = hosts.appendingPathComponent("mybox/moves/flip0009-0"), kept = hosts.appendingPathComponent("mybox/moves/flip0009-1")
        for (folder, name, body) in [(left, "a.jsonl", "box a"), (kept, "b.jsonl", "box b"), (into, "a.jsonl", "mac a"), (into, "b.jsonl", "mac b")] {
            try base.write(body, folder.appendingPathComponent(name))
        }
        try SessionFiles.replace(["a.jsonl"], from: left, into: into)
        try SessionFiles.replace(["b.jsonl"], from: kept, into: into)
        let store = MovedChats(root: root.appendingPathComponent("cache"))
        var moved = MovedChat(alias: "mybox", boxChat: "c1", boxFolder: "/b", macFolder: "/m", provider: "claude", session: session, gen: 1)
        moved.move = "flip0009-1"
        #expect(store.keep(moved))

        ChatMoves.recover(hosts: hosts, store: store)
        #expect(text(into.appendingPathComponent("a.jsonl")) == "mac a", "a switch nobody finished gives the Mac its copy back")
        #expect(text(into.appendingPathComponent("b.jsonl")) == "box b", "a move the Mac kept stays")
        #expect(!FileManager.default.fileExists(atPath: SessionFiles.before(left).path) && !FileManager.default.fileExists(atPath: SessionFiles.before(kept).path))
        #expect(text(left.appendingPathComponent("a.jsonl")) == "box a", "the staged copy stays for a later install")
    }

    @Test func aFlipSeedsFromTheMacsCopyAndPullsOnlyTheNewRows() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let boxFolder = SessionFiles.real(s.rig.folder.path), macFolder = SessionFiles.real(s.mac.path)
        let hc = try #require(s.rig.host.newChat(folder: s.rig.folder.path, provider: "claude", modelId: "haiku", title: "Repos", session: session))
        let boxFile = s.boxProjects.appendingPathComponent("\(session).jsonl")
        try base.write(ChatMoveTests.rows(boxFolder, count: 400), boxFile)
        try base.write(ChatMoveTests.rows(macFolder, count: 395), s.macProjects.appendingPathComponent("\(session).jsonl"))
        var cost = MoveCost()
        let staged = try await s.moves.stage(
            chatId: hc.id, gen: 0, boxFolder: s.rig.folder.path, macFolder: s.mac.path, moveId: "flip0008-0", stop: true, seed: true, cost: &cost
        ).get()
        let size = try #require(try FileManager.default.attributesOfItem(atPath: boxFile.path)[.size] as? Int)
        #expect(cost.rsyncReceived > 0 && cost.rsyncReceived < size / 4, "\(cost.rsyncReceived) of \(size)")
        #expect(text(staged.ready.appendingPathComponent("\(session).jsonl")) == ChatMoveTests.rows(macFolder, count: 400))
    }

    @Test func row16AnOldBoxThatSendsNoDigestsIsRefused() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let boxFolder = SessionFiles.real(s.rig.folder.path), macFolder = SessionFiles.real(s.mac.path)
        let hc = try #require(s.rig.host.newChat(folder: s.rig.folder.path, provider: "claude", modelId: "haiku", title: "Repos", session: session))
        HostDaemon.digestless.insert(hc.id)
        defer { HostDaemon.digestless.remove(hc.id) }
        try base.write(ChatMoveTests.rows(boxFolder, count: 10), s.boxProjects.appendingPathComponent("\(session).jsonl"))
        let macFile = s.macProjects.appendingPathComponent("\(session).jsonl")
        try base.write(ChatMoveTests.rows(macFolder, count: 2), macFile)
        let result = await s.moves.stage(chatId: hc.id, gen: 0, boxFolder: s.rig.folder.path, macFolder: s.mac.path, moveId: "flip0010-0")
        guard case .failure(let failure) = result else { Issue.record("a box without digests was staged from"); return }
        #expect(failure.line == ChatMoves.oldBoxLine(s.connection.alias))
        #expect(text(macFile) == ChatMoveTests.rows(macFolder, count: 2))
        #expect(!FileManager.default.fileExists(atPath: s.moves.staging.appendingPathComponent("flip0010-0").path))
    }

    @Test func row16ABoxThatCantReadItsSessionRefusesToRelease() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let hc = try #require(s.rig.host.newChat(folder: s.rig.folder.path, provider: "claude", modelId: "haiku", title: "Repos", session: session))
        let boxFile = s.boxProjects.appendingPathComponent("\(session).jsonl")
        try base.write(ChatMoveTests.rows(SessionFiles.real(s.rig.folder.path), count: 3), boxFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: boxFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: boxFile.path) }
        let result = await s.moves.stage(chatId: hc.id, gen: 0, boxFolder: s.rig.folder.path, macFolder: s.mac.path, moveId: "flip0011-0")
        guard case .failure(let failure) = result else { Issue.record("an unreadable session was released"); return }
        #expect(failure.line == "The box couldn't read the session file." && hc.record.moving == nil)
    }

    @Test func digestsCoverEveryFileAndCatchOneByte() throws {
        let root = scratch("ksd")
        defer { try? FileManager.default.removeItem(at: root) }
        try base.write("abc", root.appendingPathComponent("x.jsonl"))
        try base.write("def", root.appendingPathComponent("s/y.jsonl"))
        let digests = try #require(SessionFiles.digests(SessionFiles.Found(root: root, files: ["x.jsonl", "s/y.jsonl"])))
        #expect(digests.count == 2 && SessionFiles.matches(root, digests))
        try base.write("abd", root.appendingPathComponent("x.jsonl"))
        #expect(!SessionFiles.matches(root, digests))
        #expect(!SessionFiles.matches(root, ["../x.jsonl": digests["x.jsonl"]!]))
    }

    @Test func aFlipRightAfterTheSyncStartsWaitsForTheBoxToWatch() async throws {
        let s = try await base.sides()
        defer { s.rig.finish() }
        let defaults = UserDefaults(suiteName: "kore-switch-watch-\(UUID().uuidString)")!
        let sync = try #require(HostSync(
            pair: s.pair, connection: s.connection, box: SyncBox.via("/usr/bin/false", alias: "local", base: nil),
            root: s.rig.root.appendingPathComponent("sync-cache"), defaults: defaults))
        sync.start()
        defer { sync.stop() }
        var said: [String] = []
        let settled = await s.moves.flush(folder: s.rig.folder.path, sync: sync, wait: 0, refused: { said.append($0) })
        #expect(!settled && said.isEmpty, "\(said)")
        s.connection.release()
    }
}
