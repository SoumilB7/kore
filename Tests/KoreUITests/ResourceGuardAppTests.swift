import Darwin
import Foundation
import KoreCore
@testable import src
import Testing

@testable import KoreUI

/// The resource guard in the app: on a made-up Mac about to run out of memory, the chat's (or
/// terminal's) runaway command is ended and nothing else, the chat's turn stops with ⚠, and a
/// report-only guard only logs. One gated live check (KORE_GUARD_LIVE=1) ends a real, capped
/// allocator (1 GB) on made-up readings: nowhere near the Mac's real memory.
@MainActor @Suite("Resource guard in the app", .serialized)
struct ResourceGuardAppTests {
    func makeChat(_ provider: String) throws -> Chat {
        Chat(provider: try #require(Registry.provider(provider)), folder: URL(fileURLWithPath: "/tmp/resource-guard-tests"))
    }

    /// Ticks every 2 s of made-up time until `until` or `stop`. A stop's end runs off the main
    /// actor (`Task.detached`), long done by a real tick 2 s later; made-up ticks come at once, so
    /// each waits for the stop before it to land (a pool thread late under load made a second):
    /// for as long as it takes, the cap only against a stop that never lands (it took over 10 s
    /// at load 92).
    @discardableResult
    func run(_ app: ResourceGuardApp, _ system: MadeUpGuardSystem, seconds: Double = 240) -> [GuardAction] {
        var actions: [GuardAction] = []
        for at in stride(from: 0.0, through: seconds, by: 2) {
            let ended = system.ended.count
            let now = app.decide(system.reading(at: at), processes: system.processes())
            actions += now
            guard !app.reportOnly, now.contains(where: { if case .stop = $0 { true } else { false } }) else { continue }
            let deadline = Date().addingTimeInterval(120)
            while system.ended.count == ended, Date() < deadline { usleep(1000) }
        }
        return actions
    }

    @Test(arguments: ["claude", "codex"])
    func theRunawayCommandEndsAndTheChatStopsWithItsLine(_ provider: String) throws {
        let chat = try makeChat(provider)
        defer { chat.close() }
        ResourceGuardApp.register(chat)
        let system = MadeUpGuardSystem(rootPID: provider == "claude" ? 990_101 : 990_201)
        GuardRoots.shared.register(system.root.pid, start: system.root.start, owner: .chat(chat.id.uuidString))
        defer { GuardRoots.shared.ended(system.root.pid) }
        let app = ResourceGuardApp(system: system, ram: 16 << 30, reportOnly: false)
        let actions = run(app, system)
        #expect(actions.contains { if case .notice = $0 { true } else { false } })
        let stops = actions.compactMap { if case .stop(let unit, _) = $0 { unit } else { nil } }
        #expect(stops.count == 1)
        #expect(stops.first?.top.pid == system.shell.pid && stops.first?.named.name == "Python")
        // The command's tree, once; never the CLI or its other work.
        #expect(Set(system.ended.map(\.pid)) == [system.shell.pid, system.runaway.pid])
        #expect(chat.interruptedForResources)
        #expect(!chat.interruptedByAccount)
    }

    @Test func reportOnlyLogsAndTouchesNothing() throws {
        let chat = try makeChat("claude")
        defer { chat.close() }
        ResourceGuardApp.register(chat)
        let system = MadeUpGuardSystem(rootPID: 990_301)
        GuardRoots.shared.register(system.root.pid, start: system.root.start, owner: .chat(chat.id.uuidString))
        defer { GuardRoots.shared.ended(system.root.pid) }
        let app = ResourceGuardApp(system: system, ram: 16 << 30, reportOnly: true)
        let actions = run(app, system, seconds: 160)
        #expect(actions.contains { if case .stop = $0 { true } else { false } })  // decided
        #expect(system.ended.isEmpty && !chat.interruptedForResources)          // and did nothing
    }

    @Test func aStrangersProcessIsNeverEnded() throws {
        // The same runaway, but its root isn't a chat of this Kore's (another Kore's, or none).
        let system = MadeUpGuardSystem(rootPID: 990_401)
        GuardRoots.shared.register(system.root.pid, start: system.root.start, owner: .chat("not-a-chat-here"))
        defer { GuardRoots.shared.ended(system.root.pid) }
        let app = ResourceGuardApp(system: system, ram: 16 << 30, reportOnly: false)
        let actions = run(app, system)
        #expect(!actions.contains { if case .stop = $0 { true } else { false } })
        #expect(system.ended.isEmpty)
    }

    @Test func aTerminalsCommandEndsWithItsLineOnTheTerminal() {
        let terminal = TerminalShell(folder: URL(fileURLWithPath: "/tmp"))
        defer { terminal.close(immediately: true) }
        ResourceGuardApp.register(terminal)
        let system = MadeUpGuardSystem(rootPID: 990_501, name: "node", arguments: ["node", "server.js"])
        GuardRoots.shared.register(system.root.pid, start: system.root.start, owner: .terminal(terminal.id.uuidString))
        defer { GuardRoots.shared.ended(system.root.pid) }
        let app = ResourceGuardApp(system: system, ram: 16 << 30, reportOnly: false)
        run(app, system)
        #expect(Set(system.ended.map(\.pid)) == [system.shell.pid, system.runaway.pid])
        #expect(terminal.guardLines.contains { $0.hasPrefix("⚠ Kore stopped `node server.js`") })
    }

    final class ThreadRecording: GuardSystem, @unchecked Sendable {
        let made = MadeUpGuardSystem(rootPID: 990_601)
        let stray = GuardProcess(pid: 990_699, ppid: 1, start: 9, name: "stray", footprint: 1 << 20, written: 0)
        private let lock = NSLock()
        private var onMain: [Bool] = []
        var linked: [Bool] { lock.withLock { onMain } }
        func reading(at: Double) -> GuardReading { made.reading(at: at) }
        func processes() -> [GuardProcess] { made.processes() + [stray] }
        func arguments(_ pid: Int32) -> [String]? { made.arguments(pid) }
        func link(_ process: GuardProcess) -> Int32? {
            lock.withLock { onMain.append(Thread.isMainThread) }
            return nil
        }
        func end(_ processes: [GuardProcess.Identity], grace: Double) { made.end(processes, grace: grace) }
    }

    @Test func aTickDecidesOffTheMainThread() async throws {
        let chat = try makeChat("claude")
        defer { chat.close() }
        ResourceGuardApp.register(chat)
        let system = ThreadRecording()
        GuardRoots.shared.register(system.made.root.pid, start: system.made.root.start, owner: .chat(chat.id.uuidString))
        defer { GuardRoots.shared.ended(system.made.root.pid) }
        let app = ResourceGuardApp(system: system, ram: 16 << 30, reportOnly: true)
        for _ in 0..<3 { _ = await app.step() }
        #expect(!system.linked.isEmpty)
        #expect(!system.linked.contains(true))
        #expect(app.lastActions.isEmpty)
    }

    // MARK: Live (KORE_GUARD_LIVE=1): a real allocator, capped at 1 GB, made-up readings

    /// Real processes and signals; the Mac's readings made up (memory short, swap's room falling).
    final class LiveProcesses: GuardSystem, @unchecked Sendable {
        let readings = MadeUpGuardSystem(room: 3.5, perMinute: 0.6)
        func reading(at: Double) -> GuardReading { readings.reading(at: at) }
        func processes() -> [GuardProcess] { GuardDarwin.processes() }
        func arguments(_ pid: Int32) -> [String]? { GuardDarwin.arguments(pid) }
        func link(_ process: GuardProcess) -> Int32? { GuardDarwin.devrunCaller(process) }
        func end(_ processes: [GuardProcess.Identity], grace: Double) { GuardDarwin.end(processes, grace: grace) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KORE_GUARD_LIVE"] == "1"))
    func liveACappedAllocatorIsEndedAndItsShellIsNot() async throws {
        let chat = try makeChat("claude")
        defer { chat.close() }
        ResourceGuardApp.register(chat)
        // The "CLI": a shell running a Python that takes 50 MB every 0.1 s (each page touched) up to
        // 1 GB, then holds. Started with the chat's variable, as Kore starts a chat's CLI.
        let alloc = "import time\nb=[]\nfor _ in range(20):\n x=bytearray(50<<20)\n x[::4096]=b'\\x01'*((50<<20)//4096)\n b.append(x)\n time.sleep(0.1)\ntime.sleep(60)\n"
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "/usr/bin/python3 -c \"$ALLOC\" & wait"]
        shell.environment = ["PATH": "/usr/bin:/bin", "ALLOC": alloc, GuardOwner.chatVariable: chat.id.uuidString]
        try shell.run()
        defer { if shell.isRunning { kill(-shell.processIdentifier, SIGKILL); shell.terminate() } }
        GuardRoots.shared.started(shell.processIdentifier, environment: shell.environment, start: GuardDarwin.start(shell.processIdentifier))
        defer { GuardRoots.shared.ended(shell.processIdentifier) }
        var python: GuardProcess?
        for _ in 0..<100 where python == nil {
            python = GuardDarwin.processes().first { $0.ppid == shell.processIdentifier }
            if python == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let allocator = try #require(python)
        defer { if GuardDarwin.start(allocator.pid) == allocator.start { kill(allocator.pid, SIGKILL) } }
        let system = LiveProcesses()
        let app = ResourceGuardApp(system: system, ram: 4 << 30, reportOnly: false)
        let started = Date()
        var stopped: GuardUnit?
        var peak: Int64 = 0
        for tick in 0..<200 {
            let table = system.processes()
            peak = max(peak, table.first { $0.pid == allocator.pid }?.footprint ?? 0)
            for case .stop(let unit, _) in app.decide(system.reading(at: Double(tick) * 2), processes: table) { stopped = unit }
            if stopped != nil { break }
            try await Task.sleep(for: .milliseconds(60))
        }
        let unit = try #require(stopped)
        #expect(unit.top.pid == allocator.pid && unit.owner == .chat(chat.id.uuidString))
        // Ended within its grace (SIGTERM ends Python); its shell, the "CLI", is left running.
        var gone = false
        for _ in 0..<50 where !gone {
            gone = GuardDarwin.start(allocator.pid) != allocator.start
            if !gone { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(gone)
        #expect(shell.isRunning)
        #expect(chat.interruptedForResources)
        #expect(peak <= 1100 << 20)  // capped: never near the Mac's real memory
        print("live guard: allocator peak \(peak >> 20) MB, stopped after \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
    }
}
