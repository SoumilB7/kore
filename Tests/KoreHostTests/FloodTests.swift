import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// A backend that plays what a test hands it, nothing more.
@MainActor
final class FloodStandIn: ChatBackend {
    let events: AsyncStream<ChatEvent>
    let sink: AsyncStream<ChatEvent>.Continuation
    var sessionId: String? { "s1" }
    init() { (events, sink) = AsyncStream.makeStream() }
    func start() async throws {}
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
    func close() async { sink.finish() }
}

/// The main thread's longest gap while a test waits: a ticker every 5 ms notes how late it ran
/// (`longest`, on the clock) and how much the main thread itself worked in between (`busiest`,
/// its own CPU time): a busy Mac stretches the first, only work on the main thread the second.
@MainActor
final class MainGaps {
    private(set) var longest: Duration = .zero
    private(set) var busiest: Duration = .zero
    private var last = ContinuousClock.now
    private var lastCPU = Duration.zero
    private var task: Task<Void, Never>?

    private static func cpu() -> Duration {
        var now = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now)
        return .seconds(Int64(now.tv_sec)) + .nanoseconds(Int64(now.tv_nsec))
    }

    func start() {
        last = .now
        lastCPU = Self.cpu()
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
                guard let self else { return }
                let now = ContinuousClock.now
                let cpu = Self.cpu()
                self.longest = max(self.longest, now - self.last)
                self.busiest = max(self.busiest, cpu - self.lastCPU)
                self.last = now
                self.lastCPU = cpu
            }
        }
    }

    func stop() { task?.cancel() }
}

/// Instructions this process has retired: work, which a busy Mac doesn't stretch as it does time.
private func instructions() -> UInt64 {
    #if canImport(Darwin)
    var info = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
    return ok == 0 ? info.ri_instructions : 0
    #else
    return 0
    #endif
}

#if canImport(Darwin)
/// The calling thread's own counts so far (`THSC_CPI`: instructions, then cycles).
@_silgen_name("thread_selfcounts")
private func thread_selfcounts(_ type: Int32, _ buf: UnsafeMutableRawPointer, _ size: Int) -> Int32
#endif

/// Work the calling thread alone has done so far: its instructions retired (its CPU time where
/// the counter isn't there, in ns). Another thread's work, a busy Mac's, isn't in it.
private func threadWork() -> UInt64 {
    #if canImport(Darwin)
    var counts: (UInt64, UInt64) = (0, 0)
    if withUnsafeMutableBytes(of: &counts, { thread_selfcounts(1, $0.baseAddress!, $0.count) }) == 0 { return counts.0 }
    #endif
    var now = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now)
    return UInt64(now.tv_sec) * 1_000_000_000 + UInt64(now.tv_nsec)
}

/// What the chat's thread spends on each piece of one output: from the piece reaching the chat
/// (its log) to the chat having taken it (its row, its commands, its status: the host told, at the
/// end of the chat's dispatch). Nothing suspends in between, so no other work (another test's on
/// the main thread, however busy the process) is ever in it.
@MainActor
final class PieceCost {
    private(set) var costs: [UInt64] = []
    private var started: UInt64?

    init(_ chat: Chat, output id: String, services: HostServices) {
        let tap = chat.backendTap
        chat.backendTap = { [weak self] event in
            if case .toolOutput(let tool, _, _) = event, tool == id { self?.started = threadWork() }
            tap?(event)
        }
        let told = services.onEvent
        services.onEvent = { [weak self, weak chat] from, event in
            told?(from, event)
            guard let self, from === chat, case .toolOutput(let tool, _, _) = event, tool == id, let started = self.started else { return }
            self.costs.append(threadWork() - started)
            self.started = nil
        }
    }

    /// The pieces the chat has taken.
    var count: Int { costs.count }
    /// The median cost of the last 64 pieces (nil before there are that many).
    var recent: UInt64? { costs.count >= 64 ? median(costs.count - 64..<costs.count) : nil }

    /// The median of `costs[range]` (what a long output's tail trim adds to a few pieces doesn't
    /// move it). Nil when the chat didn't get that far.
    func median(_ range: Range<Int>) -> UInt64? {
        guard range.upperBound <= costs.count else { return nil }
        let some = costs[range].sorted()
        return some[some.count / 2]
    }
}

private func cpu() -> Duration {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let user = Duration.seconds(usage.ru_utime.tv_sec) + .microseconds(Int64(usage.ru_utime.tv_usec))
    let system = Duration.seconds(usage.ru_stime.tv_sec) + .microseconds(Int64(usage.ru_stime.tv_usec))
    return user + system
}

@Suite("kore-host, floods", .serialized)
@MainActor
struct FloodTests {
    /// What a 4 KB piece of a flood may cost the chat's thread, in instructions (it costs 1.1 million).
    static let pieceBound: UInt64 = 10_000_000
    /// The wait ends early on pieces past it where they're counted in instructions.
    #if canImport(Darwin)
    static let waitBound = pieceBound
    #else
    static let waitBound = UInt64.max
    #endif

    /// 50 MB printed by a running tool (Codex's streamed output) and by a command row, in 4 KB
    /// pieces, while another chat answers: the flood costs what it carries, its log stays
    /// bounded, and the other chat's events keep coming. Cost and fairness are counted in work
    /// (instructions, events ahead), not time, so a busy machine doesn't fail it.
    @Test func fiftyMegabytesOfOutputLeaveTheOtherChatFlowing() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        rig.host.services.backend = { _, _ in FloodStandIn() }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let loud = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil))
        let quiet = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku"))
        let client = try await StreamClient(rig, grant: grant)
        client.send(ChatFollow(chatId: loud.id, after: nil, log: nil))
        client.send(ChatFollow(chatId: quiet.id, after: nil, log: nil))
        try await until { loud.cliRunning && quiet.cliRunning }
        // A watch client follows the loud chat's transcript too: its projection runs per change.
        loud.txFollowed = true
        let loudBackend = try #require(loud.chat?.connect() as? FloodStandIn)
        let meter = PieceCost(try #require(loud.chat), output: "tool1", services: rig.host.services)
        let quietBackend = try #require(quiet.chat?.connect() as? FloodStandIn)

        loudBackend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        loudBackend.sink.yield(
            .toolStarted(ToolCall(id: "tool1", name: "Bash", detail: "cat big", input: "cat big")))
        loudBackend.sink.yield(
            .commandStarted(
                ActiveCommand(
                    id: "cmd1", kind: .shell, title: "tail -f", command: "tail -f log", folder: rig.folder.path, startedAt: .now, owner: .main,
                    output: .stream)))
        try await until { loud.stream.seq >= 3 }
        quietBackend.sink.yield(.turnStarted("q1", origin: .user, at: .now))

        let piece = String(repeating: "0123456789abcde\n", count: 256)  // 4 KB
        let pieces = 50 * 1024 * 1024 / piece.utf8.count
        let gaps = MainGaps()
        gaps.start()
        let cpu0 = cpu()
        let clock = ContinuousClock()
        let start = clock.now
        var latencies: [Duration] = []
        var ahead: [Int] = []
        let work0 = instructions()
        for i in 0..<pieces {
            loudBackend.sink.yield(.toolOutput(id: "tool1", piece))
            loudBackend.sink.yield(.commandOutput(id: "cmd1", piece))
            if i % 1000 == 0 {
                // The other chat says something; how long until its log has it.
                let before = quiet.stream.seq
                let loudBefore = loud.stream.seq
                let sent = clock.now
                quietBackend.sink.yield(.text("qb\(i)", .answer, "tick \(i) ", agent: .main))
                try await until { quiet.stream.seq > before }
                latencies.append(clock.now - sent)
                ahead.append(loud.stream.seq - loudBefore)
            }
            if i % 64 == 0 { await Task.yield() }
        }
        loudBackend.sink.yield(.toolFinished(id: "tool1", output: nil, isError: false))
        loudBackend.sink.yield(.turnFinished("t1", .completed, duration: .seconds(1)))
        // The client has the tool's end (its frames read as they come, once each). It's waited
        // for as long as the flood moves on, however slowly a busy Mac takes it (2 minutes ran
        // out at a load of 150); pieces costing past the bound end the wait at once, and a minute
        // with nothing new is a flood that stopped.
        var read = 0
        var finished = false
        var seen = (meter.count, client.frames.count)
        var moved = ContinuousClock.now
        while !finished, ContinuousClock.now - moved < .seconds(60), (meter.recent ?? 0) < Self.waitBound {
            for frame in client.frames[read...] where frame.range(of: Data("\"toolFinished\"".utf8)) != nil { finished = true }
            read = client.frames.count
            if (meter.count, read) != seen { (seen, moved) = ((meter.count, read), .now) }
            if !finished { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(finished)
        let took = clock.now - start
        let spent = cpu() - cpu0
        gaps.stop()
        // The log's lines: the tails written once a second (marked cut) apart from the rest, so
        // the check counts what the flood carried, not how many seconds a busy Mac took.
        let logLines = try Data(contentsOf: loud.stream.url).split(separator: 0x0A)
        let tails = logLines.filter { $0.range(of: Data("(output cut)".utf8)) != nil }
        let logBytes = logLines.reduce(0) { $0 + $1.count + 1 }
        let wholeBytes = logBytes - tails.reduce(0) { $0 + $1.count + 1 }
        let work = instructions() - work0
        // Pieces past the output's first megabyte (logged whole): at 2 to 6 MB, and the last ones.
        let early = meter.median(512..<1536)
        let late = meter.median(pieces - 1024..<pieces)
        print("FLOOD ahead \(ahead.max() ?? 0) instructions \(work) pieces \(meter.count) piece-early \(early ?? 0) piece-late \(late ?? 0)")
        print("FLOOD wall \(took) cpu \(spent) main-gap \(gaps.longest) worst-latency \(latencies.max() ?? .zero) log \(logBytes) whole \(wholeBytes) tails \(tails.count)")

        // What the flood cost: each 4 KB piece's own work on the chat's thread, 1.1 million
        // instructions at 2 MB as at 50 MB, alone or with every test target running at once (the
        // process's count took in the suites beside it, and the time between two pieces whatever
        // else the main thread ran). Copying all so far at each piece (the row's old append) made
        // one cost 84 million already at 2 to 6 MB, counted from piece to piece, and more with each.
        // Pieces the chat never got to cost without end.
        let (first, last) = (early ?? .max, late ?? .max)
        let reached = "the chat got to piece \(meter.costs.count) of \(pieces)"
        #expect(last / 2 < first, "piece at 2-6 MB \(first), at 50 MB \(last); \(reached)")
        #if canImport(Darwin)
        #expect(first < Self.pieceBound && last < Self.pieceBound, "pieces at 2-6 MB \(first), at 50 MB \(last) instructions; \(reached); process \(work)")
        #else
        #expect(spent < .seconds(30), "cpu \(spent)")
        #endif
        // The other chat waits for no more than what was already in flight (about 100 of the
        // loud chat's events; behind the whole backlog would be up to 2,000), however long that took.
        #expect((ahead.max() ?? 0) < 1000, "ahead \(ahead.max() ?? 0), latency \(latencies.max() ?? .zero)")
        // Each output's first megabyte is logged whole, then only its tail, once a second: the
        // rest of the 100 MB never goes in, and no tail is more than the last 64 KB.
        #expect(wholeBytes < 3 * 1024 * 1024, "log \(logBytes), \(tails.count) tails")
        #expect(tails.allSatisfy { $0.count < 2 * StreamLog.heldKept }, "longest tail \(tails.map(\.count).max() ?? 0)")
        // The running row keeps a bounded tail, and its end is the output's end.
        let kept = try #require(loud.chat?.transcriptView.log.entries.last { $0.kind == .tool }?.result)
        #expect(kept.utf8.count <= TranscriptLog.streamedKept * 2 + 64)
        #expect(kept.hasSuffix(piece))
        client.close()
    }

    /// A clone into a synced folder: thousands of new files under a long `.gitignore`. The batch
    /// is read off the main thread: the box's chats never wait on it, and every file is said.
    @Test func aCloneIntoASyncedFolderLeavesTheMainThreadFree() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kore-syncflood-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var said: [[String: Any]] = []
        var allDone = false
        let watch = SyncWatch(folder: root.path, settle: 0.05) { data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            // A relist (a change to the folder itself) says every file again, as `all`.
            said += (object["paths"] as? [[String: Any]]) ?? []
            if object["all"] as? Bool == true, object["more"] == nil { allDone = true }
        }
        watch.start()
        try await until { allDone }

        let gaps = MainGaps()
        gaps.start()
        // Written off the main thread, as git does.
        let count = 4000
        await Task.detached {
            let repo = root.appendingPathComponent("repo")
            try? FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            let rules = (0..<4800).map { "vendor/pkg\($0)/dist/" }.joined(separator: "\n")
            try? rules.write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            for i in 0..<count {
                let dir = repo.appendingPathComponent("src/m\(i % 40)/deep/er")
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: dir.appendingPathComponent("f\(i).py").path, contents: Data("x".utf8))
            }
        }.value
        // Ends as soon as every file was said; the bound only ends a watch that never would (30 s
        // ran out with the parallel gate's load, the files still coming).
        let end = ContinuousClock.now + .seconds(120)
        while Set(said.compactMap { $0["p"] as? String }).filter({ $0.hasSuffix(".py") }).count < count, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(20))
        }
        gaps.stop()
        watch.stop()
        let files = Set(said.compactMap { $0["p"] as? String }).filter { $0.hasSuffix(".py") }
        print("SYNCFLOOD files \(files.count) main-gap \(gaps.longest) main-busy \(gaps.busiest)")
        #expect(files.count == count)
        // The main thread never works 250 ms at a stretch (its own CPU time between two ticks).
        #expect(gaps.busiest < .milliseconds(250), "main busy \(gaps.busiest), gap \(gaps.longest)")
    }
}
