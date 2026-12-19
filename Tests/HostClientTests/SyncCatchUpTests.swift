import Foundation
@testable import HostClient
import LinkProtocol
import Testing

@MainActor
@Suite("paced catch-up after a side comes back", .serialized, .timeLimit(.minutes(2)))
struct SyncCatchUpTests {
    @Test func thePaceStartsLowAndFollowsTheLatestReading() {
        var pace = SyncPace()
        #expect(pace.arguments(catchingUp: true) == ["--stats", "--bwlimit=\(SyncPace.start)"], "the first copy is paced too: no burst")
        #expect(pace.arguments(catchingUp: false) == ["--stats"], "caught up: full speed")
        pace.heard("sent 2000 bytes  received 42 bytes  9000000 bytes/sec", limited: true)
        #expect(pace.limit == SyncPace.start, "a run under 1 MiB measures nothing")
        pace.heard("x\nsent 3000514 bytes  received 42 bytes  520,000.50 bytes/sec\ntotal size is 3000000  speedup is 1.00", limited: true)
        #expect(pace.limit == Int(Double(SyncPace.start) * SyncPace.probe), "a copy the cap held back probes upward")
        pace.heard("sent 3000514 bytes  received 42 bytes  300000 bytes/sec", limited: true)
        #expect(pace.limit == SyncPace.floor, "a slower link brings the cap down at once, never under the floor")
        pace.heard("sent 3000514 bytes  received 42 bytes  4000000 bytes/sec", limited: false)
        #expect(pace.limit == 4_000_000 / 2 / 1024, "half an unlimited reading")
        pace.heard("sent 3000514 bytes  received 42 bytes  1000000 bytes/sec", limited: false)
        #expect(pace.limit == 1_000_000 / 2 / 1024, "the latest reading counts, not the fastest ever")
        #expect(pace.wait(for: pace.limit * 1024) == .seconds(1))
    }

    @Test func theStatsNeverReachTheSyncsOwnReading() {
        let out = "a.txt\nFile list size: 88 B\nTotal sent: 3000514 B\nsent 3000514 bytes  received 42 bytes  175471111 bytes/sec\ntotal size is 3000000  speedup is 1.00\nb.txt"
        #expect(SyncPace.withoutStats(out) == "a.txt\nb.txt")
    }

    final class Ticks: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        @discardableResult func next() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        var on: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                let now = lock.withLock {
                    if !open { waiting.append(continuation) }
                    return open
                }
                if now { continuation.resume() }
            }
        }

        func release() {
            let waiting = lock.withLock {
                open = true
                defer { self.waiting = [] }
                return self.waiting
            }
            for waiter in waiting { waiter.resume() }
        }

        func untilCancelled() async {
            await withTaskCancellationHandler { await wait() } onCancel: { release() }
        }
    }

    final class Waits: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [Duration] = []
        func add(_ wait: Duration) { lock.withLock { all.append(wait) } }
        var paced: [Duration] { lock.withLock { all.filter { $0 > .zero && $0 < .seconds(1) } } }
    }

    func rig(boxOnly names: [String]) throws -> SyncFlapTests.Rig {
        let rig = try SyncFlapTests.Rig(files: 10)
        for name in names {
            let url = rig.box.folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("box\n".utf8).write(to: url)
        }
        return rig
    }

    func landed(_ rig: SyncFlapTests.Rig, _ name: String) -> Bool { FileManager.default.fileExists(atPath: rig.mac.appendingPathComponent(name).path) }

    func copies(_ rig: SyncFlapTests.Rig, failing: Flag, tries: Ticks) {
        let alias = rig.connection.alias
        rig.sync.runRsync = { arguments, _ in
            tries.next()
            if failing.on { return SyncProcess.Output(status: 23, out: "", err: "rsync error: some files could not be transferred (code 23)") }
            SyncFlapTests.Rig.copy(arguments, alias: alias)
            return SyncProcess.Output(status: 0, out: "", err: "")
        }
    }

    func chatMoves(_ rig: SyncFlapTests.Rig) -> ChatMoves {
        ChatMoves(connection: rig.connection, box: SyncBox.via("/usr/bin/false", alias: rig.connection.alias, base: nil))
    }

    @Test func pauseHoldsTheNextCopyUntilResumed() async throws {
        let rig = try rig(boxOnly: ["new.txt"])
        defer { rig.finish() }
        rig.sync.trees = false
        rig.sync.chatsBehind = { false }
        rig.connection.retain()
        rig.sync.start()
        #expect(rig.sync.catchingUp)
        #expect(rig.sync.pause())
        #expect(rig.sync.held)
        #expect(await until { rig.sync.heldRsyncs == 1 }, "\(rig.state)")
        #expect(rig.wire.rsyncs == 0 && !landed(rig, "new.txt"))
        rig.sync.go()
        #expect(!rig.sync.held)
        #expect(await until { landed(rig, "new.txt") }, "\(rig.state)")
        #expect(await until { !rig.sync.catchingUp }, "caught up ends the catch-up: \(rig.state)")
        #expect(!rig.sync.pause(), "nothing to pause once caught up")
        #expect(!rig.sync.held)
    }

    @Test func pauseStopsTheRunningCopyAndRunsItAgainOnResume() async throws {
        let rig = try rig(boxOnly: ["big.bin"])
        defer { rig.finish() }
        rig.sync.trees = false
        rig.sync.chatsBehind = { false }
        let alias = rig.connection.alias, calls = Ticks(), running = Gate()
        rig.sync.runRsync = { arguments, _ in
            if calls.next() == 1 {
                await running.untilCancelled()
                return SyncProcess.Output(status: 20, out: "", err: "rsync: received SIGTERM")
            }
            SyncFlapTests.Rig.copy(arguments, alias: alias)
            return SyncProcess.Output(status: 0, out: "", err: "")
        }
        rig.connection.retain()
        rig.sync.start()
        #expect(await until { calls.count == 1 }, "\(rig.state)")
        #expect(rig.sync.pause())
        #expect(await until { rig.sync.heldRsyncs == 1 }, "the stopped copy waits to run again: \(rig.state)")
        #expect(calls.count == 1 && !landed(rig, "big.bin"))
        #expect(rig.sync.notice == nil, "a paused copy isn't a failed one")
        rig.sync.go()
        #expect(await until { landed(rig, "big.bin") }, "\(rig.state)")
        #expect(calls.count == 2)
    }

    @Test func aSyncStoppedWhilePausedRunsNothingItHeld() async throws {
        let rig = try rig(boxOnly: ["held.txt"])
        defer { rig.finish() }
        rig.sync.trees = false
        rig.sync.chatsBehind = { false }
        rig.connection.retain()
        rig.sync.start()
        #expect(rig.sync.pause())
        #expect(await until { rig.sync.heldRsyncs == 1 }, "\(rig.state)")
        rig.sync.stop()
        #expect(rig.sync.heldRsyncs == 0)
        #expect(await until { rig.sync.idle }, "\(rig.state)")
        #expect(rig.wire.rsyncs == 0 && !landed(rig, "held.txt"), "\(rig.state)")
    }

    @Test func chatsGoFirstForABoundedWhileAcrossTheWholeCatchUp() async throws {
        let rig = try rig(boxOnly: ["first.txt", "second.txt"])
        defer { rig.finish() }
        let ticks = Ticks()
        rig.sync.sleep = { wait in if wait == .milliseconds(500) { ticks.next() }; await Task.yield() }
        rig.sync.batch = 1
        rig.sync.chatsWait = 4
        rig.sync.chatsBehind = { true }
        await rig.link(settle: false)
        #expect(await until { landed(rig, "first.txt") && landed(rig, "second.txt") }, "\(rig.state)")
        #expect(rig.wire.rsyncs >= 2, "one copy per file: \(rig.state)")
        #expect(ticks.count == 4, "the bound is for the whole catch-up, not each copy: \(ticks.count)")
    }

    @Test func filesWaitOnlyWhileChatsAreBehind() async throws {
        let rig = try rig(boxOnly: ["after.txt"])
        defer { rig.finish() }
        let ticks = Ticks()
        rig.sync.sleep = { wait in if wait == .milliseconds(500) { ticks.next() }; await Task.yield() }
        rig.sync.chatsBehind = { ticks.count < 2 }
        await rig.link(settle: false)
        #expect(await until { landed(rig, "after.txt") }, "\(rig.state)")
        #expect(ticks.count == 2)
    }

    @Test func theDescentTakesItsShareOfTheLinkToo() async throws {
        let rig = try rig(boxOnly: ["deep/er/a.txt"])
        defer { rig.finish() }
        let waits = Waits()
        rig.sync.sleep = { wait in waits.add(wait); await Task.yield() }
        rig.sync.chatsBehind = { false }
        await rig.link(settle: false)
        #expect(await until { landed(rig, "deep/er/a.txt") }, "\(rig.state)")
        #expect(rig.sync.treeAsks >= 1, "\(rig.state)")
        #expect(waits.paced.count == rig.sync.treeAsks, "each answer waits as long as its bytes take at the cap: \(waits.paced)")
    }

    @Test func theBoxSendsItsListAtTheCatchUpsPace() async throws {
        let rig = try rig(boxOnly: ["paced.txt"])
        defer { rig.finish() }
        rig.sync.trees = false
        rig.sync.chatsBehind = { false }
        await rig.link(settle: false)
        #expect(await until { landed(rig, "paced.txt") && !rig.sync.catchingUp }, "\(rig.state)")
        let paces = rig.wire.live?.watchPaces ?? []
        #expect(paces == [SyncPace().limit * 1024], "one list, asked at the catch-up's bytes per second: \(paces)")
    }

    @Test func aPartialCopyIsCarriedAgainAndHoldsTheFlip() async throws {
        let rig = try SyncFlapTests.Rig(files: 4)
        defer { rig.finish() }
        let failing = Flag(false), tries = Ticks(), retry = Gate()
        rig.sync.chatsBehind = { false }
        rig.sync.missRetry = .seconds(77)
        rig.sync.sleep = { wait in if wait == .seconds(77) { await retry.wait() } else { await Task.yield() } }
        copies(rig, failing: failing, tries: tries)
        await rig.link()
        let before = tries.count
        failing.on = true
        try Data("late\n".utf8).write(to: rig.box.folder.appendingPathComponent("late.txt"))
        #expect(await until { rig.sync.stalled != nil }, "\(rig.state)")
        #expect(tries.count - before >= 2, "the first miss is carried again at once, the second waits")
        #expect(rig.sync.notice == "Sync paused · couldn't copy 1 file")
        #expect(rig.sync.unsettled > 0 && !landed(rig, "late.txt"), "the round isn't recorded: \(rig.state)")

        var said: [String] = []
        let settled = await chatMoves(rig).flush(folder: rig.box.folder.path, sync: rig.sync, wait: 5, refused: { said.append($0) })
        #expect(!settled && said == ["Sync paused · couldn't copy 1 file"], "the flip is refused at once, not after the wait")

        failing.on = false
        retry.release()
        #expect(await until { landed(rig, "late.txt") && rig.sync.unsettled == 0 }, "\(rig.state)")
        #expect(rig.sync.stalled == nil && rig.sync.notice == nil && rig.sync.misses == 0)
    }

    @Test func aWholeRoundThatMissedAsksForTheListAgain() async throws {
        let rig = try rig(boxOnly: ["first.txt"])
        defer { rig.finish() }
        let failing = Flag(true), tries = Ticks(), retry = Gate()
        rig.sync.chatsBehind = { false }
        rig.sync.missRetry = .seconds(77)
        rig.sync.sleep = { wait in if wait == .seconds(77) { await retry.wait() } else { await Task.yield() } }
        copies(rig, failing: failing, tries: tries)
        rig.connection.retain()
        rig.sync.start()
        #expect(await until { rig.sync.stalled != nil }, "\(rig.state)")
        #expect(rig.sync.wholeLists == 2, "\(rig.state)")
        #expect(rig.sync.catchingUp && rig.sync.unsettled > 0, "a missed round isn't caught up")
        failing.on = false
        retry.release()
        #expect(await until { landed(rig, "first.txt") && !rig.sync.catchingUp }, "\(rig.state)")
        #expect(rig.sync.unsettled == 0 && rig.sync.wholeLists == 3)
    }

    @Test func theFlushAsksTheBoxAgainUntilItSettles() async throws {
        let rig = try SyncFlapTests.Rig(files: 2)
        defer { rig.finish() }
        await rig.link()
        var moves = chatMoves(rig)
        let asks = Ticks()
        moves.reask = 0
        moves.askFlush = { _, _ in
            let n = asks.next()
            return MoveResult(id: "t", ok: true, settled: n >= 3, pending: n >= 3 ? 0 : 2, watching: true)
        }
        var left: [Int] = []
        #expect(await moves.flush(folder: rig.box.folder.path, sync: rig.sync, wait: 30, progress: { left.append($0) }))
        #expect(asks.count == 3 && left.first == 2 && left.last == 0, "\(left)")

        let again = Ticks()
        moves.askFlush = { _, _ in MoveResult(id: "t", ok: true, settled: false, pending: 1, watching: again.next() < 2) }
        var said: [String] = []
        #expect(!(await moves.flush(folder: rig.box.folder.path, sync: rig.sync, wait: 30, refused: { said.append($0) })))
        #expect(again.count == 2 && said == ["\(NodeNames.name(rig.connection.alias)) isn't watching this folder"], "\(said)")
    }
}
