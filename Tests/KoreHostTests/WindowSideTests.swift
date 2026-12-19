import Foundation
import KoreCore
import LinkProtocol
import Testing

@testable import KoreHost
@testable import src

extension MoveTests {
    func side(
        _ client: StreamClient, _ phase: SidePhase, _ rig: Rig, gen: Int = 0, op: String = "f1f1f1f1-0000-4000-8000-000000000001", to: String = "mac",
        released: [String]? = nil
    ) async throws -> MoveResult {
        var args = ControlArgs(folder: rig.host.folder.path, phase: phase.rawValue, gen: gen, moveId: op, host: "MacBook")
        args.side = to
        args.released = released
        return try await command(client, .windowSide, args)
    }

    func session(_ rig: Rig) throws {
        try write(Self.claudeRows(SessionFiles.real(rig.host.folder.path), session: rig.session), rig.projects.appendingPathComponent("\(rig.session).jsonl"))
    }

    @Test func oneSwitchHoldsTheFolderThenHandsItToTheMacForGood() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        try session(rig)
        let client = try await StreamClient(rig.host, grant: rig.grant)
        let start = try await side(client, .get, rig)
        #expect(start.side == WindowSide() && start.chats == [rig.hc.id])

        #expect(try await side(client, .prepare, rig, gen: 4).code == .staleGen)
        let prepared = try await side(client, .prepare, rig)
        #expect(prepared.side?.pending?.op == "f1f1f1f1-0000-4000-8000-000000000001" && prepared.side?.pending?.interrupted == [])
        #expect(try await side(client, .prepare, rig).ok)
        #expect(try await side(client, .prepare, rig, op: "f2f2f2f2-0000-4000-8000-000000000002").code == .busy)
        #expect(try await client.call(rig.hc.id, .send(text: "hi", files: [], queued: nil, id: "m")).code == .moving)
        let new = rig.host.host.apply(.control(.chatNew, ControlArgs(provider: "claude", folder: rig.host.folder.path)), id: "n", control: .full) { _ in }
        #expect(new?.code == .moving)

        #expect(try await release(client, rig, "prepare", "f1f1f1f1-0000-4000-8000-000000000001-0").ok)
        let committed = try await side(client, .commit, rig, released: [rig.hc.id])
        #expect(committed.side?.host == rig.grant.name || committed.side?.onBox == false)
        #expect(committed.side?.gen == 1 && committed.side?.pending == nil && committed.side?.name == "MacBook")
        #expect(try await side(client, .commit, rig, released: [rig.hc.id]).side == committed.side)
        #expect(try await client.call(rig.hc.id, .send(text: "hi", files: [], queued: nil, id: "m")).code == .moving, "held until the Mac takes the chat")
        #expect(try await release(client, rig, "commit", "f1f1f1f1-0000-4000-8000-000000000001-0").ok)
        #expect(try await client.call(rig.hc.id, .send(text: "hi", files: [], queued: nil, id: "m")).code == .elsewhere)

        rig.host.restart()
        try rig.host.host.start()
        let after = try await StreamClient(rig.host, grant: rig.grant)
        #expect(try await side(after, .get, rig).side == committed.side)
        let back = try await side(after, .prepare, rig, gen: 1, op: "f3f3f3f3-0000-4000-8000-000000000003", to: WindowSide.box)
        #expect(back.side?.pending?.to == WindowSide.box)
        let home = try await side(after, .commit, rig, gen: 1, op: "f3f3f3f3-0000-4000-8000-000000000003", to: WindowSide.box)
        #expect(home.side?.onBox == true && home.side?.gen == 2)
        #expect(!HostDaemon.continuing(rig.hc, id: "f3f3f3f3-0000-4000-8000-000000000003-0", text: "Continue"), "it wasn't cut off")
        client.close()
        after.close()
    }

    @Test func anAbortFreesTheFolderAndAFailedSaveChangesNothing() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        let client = try await StreamClient(rig.host, grant: rig.grant)
        #expect(try await side(client, .prepare, rig).ok)
        #expect(try await side(client, .abort, rig).side == WindowSide())
        #expect(HostDaemon.held(rig.hc) == nil)

        rig.host.host.sides?.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        let refused = try await side(client, .prepare, rig, op: "f4f4f4f4-0000-4000-8000-000000000004")
        #expect(refused.code == .busy && refused.message?.hasPrefix("The box couldn't save the switch") == true)
        #expect(try await side(client, .get, rig).side == WindowSide() && HostDaemon.held(rig.hc) == nil)
        client.close()
    }

    @Test func aMoveTheMacRepeatsWithTheSameIdIsAnsweredAgainNotRefused() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        let folder = SessionFiles.real(rig.host.folder.path)
        try write(Self.claudeRows(folder, session: rig.session), rig.projects.appendingPathComponent("\(rig.session).jsonl"))
        let client = try await StreamClient(rig.host, grant: rig.grant)
        let op = "f5f5f5f5-0000-4000-8000-000000000005-0"
        let first = try #require(try await command(client, .chatRelease, ControlArgs(chatId: rig.hc.id, phase: "prepare", gen: 0, moveId: op, stop: true)).move)
        let again = try #require(try await command(client, .chatRelease, ControlArgs(chatId: rig.hc.id, phase: "prepare", gen: 0, moveId: op, stop: true)).move)
        #expect(first.moveId == op && again.moveId == op && again.files == first.files)
        let committed = try await command(client, .chatRelease, ControlArgs(chatId: rig.hc.id, phase: "commit", gen: 0, moveId: op, host: "MacBook"))
        #expect(committed.ok && committed.owner?.move == op)
        let repeated = try await command(client, .chatRelease, ControlArgs(chatId: rig.hc.id, phase: "commit", gen: 0, moveId: op, host: "MacBook"))
        #expect(repeated.ok && repeated.owner == committed.owner)
        client.close()
    }

    func release(_ client: StreamClient, _ rig: Rig, _ phase: String, _ op: String) async throws -> MoveResult {
        try await command(client, .chatRelease, ControlArgs(chatId: rig.hc.id, phase: phase, gen: 0, moveId: op, stop: true, host: "MacBook"))
    }

    @Test func aSwitchNoMacFinishesEndsOnTheBoxByItselfEvenAfterARestart() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        try write(Self.claudeRows(SessionFiles.real(rig.host.folder.path), session: rig.session), rig.projects.appendingPathComponent("\(rig.session).jsonl"))
        let op = "f6f6f6f6-0000-4000-8000-000000000006"
        let client = try await StreamClient(rig.host, grant: rig.grant)
        let at = try #require(try await side(client, .prepare, rig, op: op).side?.pending?.at)
        #expect(try await release(client, rig, "prepare", op + "-0").ok)
        client.close()
        rig.host.restart()
        try rig.host.host.start()
        let hc = try #require(rig.host.host.chat(rig.hc.id))
        #expect(HostDaemon.held(hc)?.code == .moving && hc.record.moving?.moveId == op + "-0")
        rig.host.host.expireSides(at: at + HostSides.pendingLimit - 1)
        #expect(rig.host.host.sides?.side(of: rig.host.folder.path)?.side.pending?.op == op)
        rig.host.host.sides?.touch(op + "-0", at: at + HostSides.pendingLimit)
        rig.host.host.expireSides(at: at + HostSides.pendingLimit + 1)
        #expect(rig.host.host.sides?.side(of: rig.host.folder.path)?.side.pending?.op == op, "a Mac still asking keeps it")
        rig.host.host.expireSides(at: at + 2 * HostSides.pendingLimit + 2)
        #expect(rig.host.host.sides?.side(of: rig.host.folder.path)?.side == WindowSide() && hc.record.moving == nil && HostDaemon.held(hc) == nil)
        let after = try await StreamClient(rig.host, grant: rig.grant)
        #expect(try await side(after, .commit, rig, op: op).code == .staleGen, "the Mac's late commit is refused, so it undoes")
        let got = try await side(after, .get, rig), again = try await side(after, .get, rig)
        #expect(got.side == WindowSide() && again.side == WindowSide())
        let aborted = try await side(after, .abort, rig, op: op), twice = try await side(after, .abort, rig, op: op)
        #expect(aborted.ok && twice.ok)
        after.close()
    }

    @Test func noSaveFailsQuietlyBeforeItsAnswer() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        try write(Self.claudeRows(SessionFiles.real(rig.host.folder.path), session: rig.session), rig.projects.appendingPathComponent("\(rig.session).jsonl"))
        let op = "f7f7f7f7-0000-4000-8000-000000000007"
        let client = try await StreamClient(rig.host, grant: rig.grant)
        defer { client.close() }
        #expect(try await side(client, .prepare, rig, op: op).ok)
        let write = HostChat.write
        defer { HostChat.write = write }
        let mine = rig.host.root.lastPathComponent
        let full: @MainActor (Data, URL) throws -> Void = { data, url in
            if url.path.contains(mine) { throw CocoaError(.fileWriteOutOfSpace) }
            try write(data, url)
        }
        HostChat.write = full
        let hold = try await release(client, rig, "prepare", op + "-0")
        #expect(hold.code == .busy && rig.hc.record.moving == nil, "\(hold)")
        HostChat.write = write
        #expect(try await release(client, rig, "prepare", op + "-0").ok && rig.hc.record.moving != nil)
        HostChat.write = full
        let abort = try await side(client, .abort, rig, op: op)
        #expect(abort.code == .busy && rig.hc.record.moving != nil && rig.host.host.sides?.side(of: rig.host.folder.path)?.side.pending != nil)
        HostChat.write = write
        #expect(try await side(client, .abort, rig, op: op).side == WindowSide() && rig.hc.record.moving == nil)
    }

    @Test func aChatThatWontStopKeepsTheWindowHeldAndPrepareRefuses() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        let hang = SideHangCLI()
        rig.host.host.services.backend = { _, _ in hang }
        let chat = try #require(rig.host.host.live(rig.hc))
        await chat.startOnce()
        #expect(hang.began)
        let wait = HostSides.wait
        defer { HostSides.wait = wait }
        HostSides.wait = { _ in }
        let client = try await StreamClient(rig.host, grant: rig.grant)
        defer { client.close() }
        let first = try await side(client, .prepare, rig)
        #expect(first.code == .busy && first.message == HostDaemon.unstoppedLine, "\(first)")
        #expect(HostDaemon.held(rig.hc)?.code == .moving)
        #expect(try await side(client, .prepare, rig).code == .busy)
        hang.free()
        HostSides.wait = { _ in for await _ in AsyncStream<Void> { _ in } {} }
        #expect(try await side(client, .prepare, rig).ok)
    }

    @Test func aToMacCommitNeedsEveryChatReleasedByTheMacThatPrepared() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        try session(rig)
        let op = "a1a1a1a1-0000-4000-8000-000000000001"
        let client = try await StreamClient(rig.host, grant: rig.grant)
        let desk = try GrantStore(rig.host.paths.grants).allow("desk", control: .full, socket: rig.host.paths.socket)
        let other = try await StreamClient(rig.host, grant: desk)
        defer { client.close(); other.close() }
        let prepared = try await side(client, .prepare, rig, op: op)
        #expect(prepared.side?.pending?.by == rig.grant.name && prepared.side?.pending?.stopped == true, "row 17")
        #expect(try await side(client, .commit, rig, op: op).message?.contains("haven't moved to the Mac") == true, "row 14")
        #expect(try await side(other, .commit, rig, op: op).message == "Another Mac is switching this window.", "row 17")
        #expect(try await side(other, .abort, rig, op: op).code == .busy, "row 17")
        let alone = try await release(client, rig, "prepare", "b2b2b2b2-0000-4000-8000-000000000002-0")
        #expect(alone.code == .moving && alone.message == HostDaemon.wholeWindowLine, "row 14")
        let staged = try await release(client, rig, "prepare", op + "-0")
        #expect(staged.ok && staged.move?.digests?.isEmpty == false, "row 8")
        #expect(try await side(client, .commit, rig, op: op, released: ["someone-else"]).code == .busy)
        let committed = try await side(client, .commit, rig, op: op, released: [rig.hc.id])
        #expect(committed.ok && committed.side?.onBox == false, "\(committed)")
        #expect(try await release(client, rig, "commit", op + "-0").ok)
    }

    @Test func aWindowWhoseChatsAlreadyLeftDoesntExpireIntoTwoOwners() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        try session(rig)
        let op = "a3a3a3a3-0000-4000-8000-000000000003"
        let client = try await StreamClient(rig.host, grant: rig.grant)
        let at = try #require(try await side(client, .prepare, rig, op: op).side?.pending?.at)
        #expect(try await release(client, rig, "prepare", op + "-0").ok)
        #expect(try await release(client, rig, "commit", op + "-0").ok)
        client.close()
        rig.host.host.expireSides(at: at + 3 * HostSides.pendingLimit)
        #expect(rig.host.host.sides?.side(of: rig.host.folder.path)?.side.pending?.op == op, "row 14: kept, not cleared")
        #expect(rig.host.host.sides?.held(rig.host.folder.path)?.message.contains("stopped partway") == true)
        rig.host.host.sides?.touch(op + "-1", at: at + 10 * HostSides.pendingLimit)
        rig.host.restart()
        try rig.host.host.start()
        #expect(rig.host.host.sides?.stale(at: at + 10 * HostSides.pendingLimit + HostSides.pendingLimit - 1).isEmpty == true, "touched survives a restart")
    }

    @Test func theBoxTakesBackAChatTheMacNeverInstalled() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        try session(rig)
        let op = "a4a4a4a4-0000-4000-8000-000000000004-0"
        let client = try await StreamClient(rig.host, grant: rig.grant)
        defer { client.close() }
        let never = try await command(client, .chatRelease, ControlArgs(chatId: rig.hc.id, phase: "abort", gen: 0, moveId: op, host: "MacBook").reclaiming)
        #expect(never.ok && rig.hc.record.owner == nil && HostDaemon.held(rig.hc) == nil, "never released: ok, nothing changes")
        #expect(try await release(client, rig, "prepare", op).ok)
        #expect(try await release(client, rig, "commit", op).owner?.host == rig.grant.name)
        let back = try await command(client, .chatRelease, ControlArgs(chatId: rig.hc.id, phase: "abort", gen: 0, moveId: op, host: "MacBook").reclaiming)
        #expect(back.ok && back.owner?.onBox == true && HostDaemon.held(rig.hc) == nil, "row 6: \(back)")
        #expect(try await command(client, .chatRelease, ControlArgs(chatId: rig.hc.id, phase: "abort", gen: 0, moveId: op, host: "MacBook").reclaiming).owner == back.owner)
        #expect(try await release(client, rig, "commit", op).ok == false, "a stale commit doesn't hand it over again")
    }

    @Test func getSaysHowBigTheSessionsAreAndHowMuchRoomTheBoxHas() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        try session(rig)
        let client = try await StreamClient(rig.host, grant: rig.grant)
        defer { client.close() }
        let got = try await side(client, .get, rig)
        let bytes = Int64(try Data(contentsOf: rig.projects.appendingPathComponent("\(rig.session).jsonl")).count)
        #expect(got.sessionBytes == bytes && (got.stateFree ?? 0) > 0, "row 15")
    }

    @Test func anUnreadableSwitchRecordHoldsEveryFolderAndIsNeverOverwritten() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        let url = rig.host.paths.state.appendingPathComponent("sides.json")
        try Data("{not json".utf8).write(to: url)
        rig.host.restart()
        try rig.host.host.start()
        let hc = try #require(rig.host.host.chat(rig.hc.id))
        #expect(HostDaemon.held(hc)?.message == HostSides.unreadableLine && !hc.ownedHere, "row 21")
        let client = try await StreamClient(rig.host, grant: rig.grant)
        defer { client.close() }
        #expect(try await side(client, .prepare, rig).message == HostSides.unreadableLine)
        #expect(try Data(contentsOf: url) == Data("{not json".utf8))
    }

    @Test func aRevokedOrRehomedMacsWindowComesBackToTheBox() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        try session(rig)
        let op = "a5a5a5a5-0000-4000-8000-000000000005"
        let client = try await StreamClient(rig.host, grant: rig.grant)
        _ = try await side(client, .prepare, rig, op: op)
        _ = try await release(client, rig, "prepare", op + "-0")
        #expect(try await side(client, .commit, rig, op: op, released: [rig.hc.id]).ok)
        client.close()
        let device = UUID()
        rig.host.host.rehome(grant: rig.grant.name, to: device)
        #expect(rig.host.host.sides?.side(of: rig.host.folder.path)?.side.host == device.uuidString.lowercased(), "row 18: rehome")
        try rig.host.host.sides?.put(rig.host.folder.path, WindowSide(host: rig.grant.name, gen: 1, op: op))
        #expect(GrantStore(rig.host.paths.grants).revoke(rig.grant.name))
        rig.host.host.homeSides()
        #expect(rig.host.host.sides?.side(of: rig.host.folder.path)?.side == WindowSide(gen: 2), "row 18: revoked")
        try rig.host.host.sides?.put(rig.host.folder.path, WindowSide(host: "gone-mac", gen: 2, op: op))
        try HostPaths.privateFile(Data((rig.host.folder.path + "\n").utf8), to: HostDaemon.resetAsks(rig.host.paths))
        rig.host.host.devicesChanged()
        #expect(rig.host.host.sides?.side(of: rig.host.folder.path)?.side == WindowSide(gen: 3), "row 18: kore-host side reset")
        #expect(!FileManager.default.fileExists(atPath: HostDaemon.resetAsks(rig.host.paths).path))
    }

    @Test func nothingOnTheBoxStartsAChatInAWindowItDoesntRun() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        let after = HostDaemon.heldWakeAfter
        defer { HostDaemon.heldWakeAfter = after }
        var wake: DispatchWorkItem?
        HostDaemon.heldWakeAfter = { _, item in wake = item }
        rig.host.host.wakeForHeld(rig.hc, at: Date())
        let client = try await StreamClient(rig.host, grant: rig.grant)
        defer { client.close() }
        #expect(try await side(client, .prepare, rig).ok)
        #expect(wake?.isCancelled == true, "row 2: the held wake is cancelled")
        #expect(rig.host.host.live(rig.hc) == nil && !rig.hc.ownedHere, "row 2")
        #expect(rig.host.host.newChat(folder: rig.host.folder.path, provider: "claude", modelId: nil) == nil, "row 7")
        #expect(rig.host.host.newChat(folder: rig.host.folder.path, provider: "claude", modelId: nil, adopting: true) != nil, "row 7: adopt only")
    }

    @Test func aFlipResumesOnlyTheChatsItCutOff() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        rig.host.host.services.backend = { _, _ in BusyStandIn() }
        let chat = try #require(rig.host.host.live(rig.hc))
        chat.approvals.apply(.approvalRequested(Approval(id: "c1", title: "Allow Bash?", detail: nil, body: "ls", canAlwaysAllow: false, questions: [])))
        let op = "a6a6a6a6-0000-4000-8000-000000000006"
        let client = try await StreamClient(rig.host, grant: rig.grant)
        defer { client.close() }
        let prepared = try await side(client, .prepare, rig, op: op, to: WindowSide.box)
        #expect(prepared.side?.pending?.interrupted == [rig.hc.id] && prepared.side?.pending?.asked == [rig.hc.id], "stopped on a card")
        #expect(try await side(client, .commit, rig, op: op, to: WindowSide.box).ok)
        #expect(HostDaemon.continuing(rig.hc, id: op + "-0", text: "It was asking: Allow Bash? Ask again."), "B15: the re-ask line, any text")
        #expect(!HostDaemon.continuing(rig.hc, id: "a7a7a7a7-0000-4000-8000-000000000007-0", text: "Continue"))
    }
}

extension ChatOpsTests {
    @Test func aContinueToAChatAdoptedByTheFlipIsTakenOnceToo() async throws {
        let backend = StreamStandIn()
        let (rig, _) = try rig(backend)
        defer { rig.finish() }
        try rig.host.sides?.put(HostDaemon.standard(rig.folder.path), WindowSide(gen: 2, op: "f5f5"))
        let adopted = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku", shape: { $0.adoptedMove = "f5f5-1" }))
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(HostDaemon.continuing(adopted, id: "f5f5-1", text: "Ask it again"))
        #expect(!HostDaemon.continuing(adopted, id: "f5f5-0", text: "Continue"))
        #expect(try await client.call(adopted.id, .send(text: "Continue", files: [], queued: nil, id: "f5f5-1")).ok)
        #expect(try await client.call(adopted.id, .send(text: "Continue", files: [], queued: nil, id: "f5f5-1")).ok)
        #expect(try await client.call(adopted.id, .send(text: "after", files: [], queued: nil, id: "m3")).ok)
        try await until { backend.calls.contains { $0.hasPrefix("send after") } }
        #expect(backend.calls.filter { $0.hasPrefix("send Continue") }.count == 1, "\(backend.calls)")
    }

    @Test func aFlipsContinueSentAgainIsTakenOnce() async throws {
        let backend = StreamStandIn()
        let (rig, hc) = try rig(backend)
        defer { rig.finish() }
        try rig.host.sides?.put(HostDaemon.standard(rig.folder.path), WindowSide(gen: 2, op: "f4f4"))
        rig.host.sides?.resumes("f4f4", [hc.id])
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await client.call(hc.id, .send(text: "Continue", files: [], queued: nil, id: "f4f4-0")).ok)
        #expect(try await client.call(hc.id, .send(text: "Continue", files: [], queued: nil, id: "f4f4-0")).ok)
        #expect(try await client.call(hc.id, .send(text: "after", files: [], queued: nil, id: "m2")).ok)
        try await until { backend.calls.contains { $0.hasPrefix("send after") } }
        #expect(backend.calls.filter { $0.hasPrefix("send Continue") }.count == 1, "\(backend.calls)")
    }
}

@MainActor
final class SideHangCLI: ChatBackend {
    let events: AsyncStream<ChatEvent>
    let sink: AsyncStream<ChatEvent>.Continuation
    private let gate = AsyncStream<Void>.makeStream()
    private(set) var began = false
    var sessionId: String? { nil }
    init() { (events, sink) = AsyncStream.makeStream() }
    func free() { gate.continuation.finish() }
    func start() async throws { began = true }
    func noteNextTurn(_ note: String) {}
    func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool { true }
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
    func close() async {
        for await _ in gate.stream {}
        sink.finish()
    }
}

extension ControlArgs {
    var reclaiming: ControlArgs {
        var args = self
        args.reclaim = true
        return args
    }
}
