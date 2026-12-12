import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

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
@_silgen_name("thread_selfcounts")
private func thread_selfcounts(_ type: Int32, _ buf: UnsafeMutableRawPointer, _ size: Int) -> Int32
#endif

private func threadWork() -> UInt64 {
    #if canImport(Darwin)
    var counts: (UInt64, UInt64) = (0, 0)
    if withUnsafeMutableBytes(of: &counts, { thread_selfcounts(1, $0.baseAddress!, $0.count) }) == 0 { return counts.0 }
    #endif
    var now = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now)
    return UInt64(now.tv_sec) * 1_000_000_000 + UInt64(now.tv_nsec)
}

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

    var count: Int { costs.count }
    var recent: UInt64? { costs.count >= 64 ? median(costs.count - 64..<costs.count) : nil }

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
    static let pieceBound: UInt64 = 10_000_000
    #if canImport(Darwin)
    static let waitBound = pieceBound
    #else
    static let waitBound = UInt64.max
    #endif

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

        let piece = String(repeating: "0123456789abcde\n", count: 256)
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
        let logLines = try Data(contentsOf: loud.stream.url).split(separator: 0x0A)
        let tails = logLines.filter { $0.range(of: Data("(output cut)".utf8)) != nil }
        let logBytes = logLines.reduce(0) { $0 + $1.count + 1 }
        let wholeBytes = logBytes - tails.reduce(0) { $0 + $1.count + 1 }
        let work = instructions() - work0
        let early = meter.median(512..<1536)
        let late = meter.median(pieces - 1024..<pieces)
        print("FLOOD ahead \(ahead.max() ?? 0) instructions \(work) pieces \(meter.count) piece-early \(early ?? 0) piece-late \(late ?? 0)")
        print("FLOOD wall \(took) cpu \(spent) main-gap \(gaps.longest) worst-latency \(latencies.max() ?? .zero) log \(logBytes) whole \(wholeBytes) tails \(tails.count)")

        let (first, last) = (early ?? .max, late ?? .max)
        let reached = "the chat got to piece \(meter.costs.count) of \(pieces)"
        #expect(last / 2 < first, "piece at 2-6 MB \(first), at 50 MB \(last); \(reached)")
        #if canImport(Darwin)
        #expect(first < Self.pieceBound && last < Self.pieceBound, "pieces at 2-6 MB \(first), at 50 MB \(last) instructions; \(reached); process \(work)")
        #else
        #expect(spent < .seconds(30), "cpu \(spent)")
        #endif
        #expect((ahead.max() ?? 0) < 1000, "ahead \(ahead.max() ?? 0), latency \(latencies.max() ?? .zero)")
        #expect(wholeBytes < 3 * 1024 * 1024, "log \(logBytes), \(tails.count) tails")
        #expect(tails.allSatisfy { $0.count < 2 * StreamLog.heldKept }, "longest tail \(tails.map(\.count).max() ?? 0)")
        let kept = try #require(loud.chat?.transcriptView.log.entries.last { $0.kind == .tool }?.result)
        #expect(kept.utf8.count <= TranscriptLog.streamedKept * 2 + 64)
        #expect(kept.hasSuffix(piece))
        client.close()
    }

    @Test func aCloneIntoASyncedFolderLeavesTheMainThreadFree() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kore-syncflood-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var said: [[String: Any]] = []
        var allDone = false
        let watch = SyncWatch(folder: root.path, settle: 0.05) { data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            said += (object["paths"] as? [[String: Any]]) ?? []
            if object["all"] as? Bool == true, object["more"] == nil { allDone = true }
        }
        watch.start()
        try await until { allDone }

        let gaps = MainGaps()
        gaps.start()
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
        let end = ContinuousClock.now + .seconds(120)
        while Set(said.compactMap { $0["p"] as? String }).filter({ $0.hasSuffix(".py") }).count < count, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(20))
        }
        gaps.stop()
        watch.stop()
        let files = Set(said.compactMap { $0["p"] as? String }).filter { $0.hasSuffix(".py") }
        print("SYNCFLOOD files \(files.count) main-gap \(gaps.longest) main-busy \(gaps.busiest)")
        #expect(files.count == count)
        #expect(gaps.busiest < .milliseconds(250), "main busy \(gaps.busiest), gap \(gaps.longest)")
    }
}
