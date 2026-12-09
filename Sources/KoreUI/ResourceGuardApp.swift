import Foundation
import KoreCore
import Observation
import src

/// Kore's resource guard in the app (scratch/resource-guard/PROPOSAL.md, `GuardEngine`): when a
/// chat's or a Kore terminal's work is about to take the Mac down, Kore ends that work, stops the
/// chat's turn with ⚠ on its tab, and says why in one line; the model hears it with the next
/// message. Docker's containers are named, never stopped. Nothing outside what Kore started is
/// touched.
///
/// Cost: with no chat at work and memory fine, nothing runs: the kernel's memory-pressure event
/// and the chats' own observation arm it. Armed, one tick every 2 s reads a few sysctls, one
/// statfs and the process table and decides, all off the main thread; the main thread only does
/// what it decided.
@MainActor
package final class ResourceGuardApp {
    /// The running app's; nil in tests and anything else that never started it.
    package private(set) static var current: ResourceGuardApp?

    /// Report-only (a dev switch, `KORE_GUARD_REPORT=1` or the `ResourceGuardReportOnly` default):
    /// what it would do is logged with its margins; nothing is ended or shown.
    package let reportOnly: Bool
    package private(set) var engine: GuardEngine
    private let system: any GuardSystem
    private let tick: Duration
    private var pressure: DispatchSourceMemoryPressure?
    private var pressured = false
    private var working = 0
    private var loop: Task<Void, Never>?
    private let origin = ContinuousClock.now
    private var tracking = 0
    /// What the last tick decided (storylines and tests).
    private(set) var lastActions: [GuardAction] = []

    private struct WeakChat { weak var chat: Chat? }
    private struct WeakTerminal { weak var terminal: TerminalShell? }
    private static var chats: [WeakChat] = []
    private static var terminals: [String: WeakTerminal] = [:]

    package init(system: any GuardSystem = DarwinGuardSystem(), ram: Int64 = GuardDarwin.ram, tick: Duration = .seconds(2),
         reportOnly: Bool = ProcessInfo.processInfo.environment["KORE_GUARD_REPORT"] == "1"
             || UserDefaults.standard.bool(forKey: "ResourceGuardReportOnly")) {
        self.system = system
        self.tick = tick
        self.reportOnly = reportOnly
        engine = GuardEngine(GuardThresholds(ram: ram))
    }

    /// Made once as the app starts.
    static func start() {
        // A storyline host runs made-up CLIs: its storylines bring their own guard (`use`).
        guard current == nil, !StoryHost.installed else { return }
        let app = ResourceGuardApp()
        current = app
        app.watchPressure()
        app.track()
        UILog.event("guard-start", ["ram": GuardLines.gb(app.engine.thresholds.ram), "report": app.reportOnly ? "yes" : nil])
    }

    /// A storyline's or test's guard in place of the app's.
    package static func use(_ app: ResourceGuardApp?) {
        current?.loop?.cancel()
        current = app
        app?.track()
    }

    package static func register(_ chat: Chat) {
        chats.removeAll { $0.chat == nil }
        chats.append(WeakChat(chat: chat))
        current?.track()
    }

    static func register(_ terminal: TerminalShell) {
        terminals = terminals.filter { $0.value.terminal != nil }
        terminals[terminal.id.uuidString] = WeakTerminal(terminal: terminal)
    }

    // MARK: Arming

    private func watchPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self, let source else { return }
                self.pressured = !source.data.contains(.normal)
                self.arm()
            }
        }
        source.activate()
        pressure = source
    }

    /// Chats at work (a turn, agents, commands): reads them again whenever one changes.
    private func track() {
        tracking &+= 1
        let generation = tracking
        let chats = Self.chats.compactMap(\.chat)
        let working = withObservationTracking {
            chats.reduce(0) { $0 + ($1.hasWork ? 1 : 0) }
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.tracking == generation else { return }
                self.track()
            }
        }
        self.working = working
        arm()
    }

    private var armed: Bool { pressured || working > 0 }

    private func arm() {
        guard armed, loop == nil else { return }
        loop = Task { [weak self] in
            while let self, !Task.isCancelled {
                let keep = await self.step()
                if !keep { break }
                try? await Task.sleep(for: self.tick)
            }
            self?.loop = nil
        }
    }

    /// One tick; false once disarmed (memory fine, nothing at work, and nothing pressured).
    @discardableResult
    func step() async -> Bool {
        let at = (ContinuousClock.now - origin).seconds
        let system = system
        let known = knownOwners()
        let before = engine
        let (reading, processes, actions, after) = await Task.detached(priority: .utility) {
            var engine = before
            let reading = system.reading(at: at)
            let processes = system.processes()
            let actions = Self.tick(&engine, reading, processes: processes, known: known, system: system)
            return (reading, processes, actions, engine)
        }.value
        engine = after
        lastActions = actions
        for action in actions { perform(action, table: processes) }
        if !armed && !reading.pressured {
            engine.disarm()
            return false
        }
        return true
    }

    /// The engine's decisions for one reading, and doing them (tests call it with made-up readings).
    @discardableResult
    package func decide(_ reading: GuardReading, processes: [GuardProcess]?) -> [GuardAction] {
        let actions = Self.tick(&engine, reading, processes: processes, known: knownOwners(), system: system)
        lastActions = actions
        for action in actions { perform(action, table: processes ?? []) }
        return actions
    }

    nonisolated private static func tick(
        _ engine: inout GuardEngine, _ reading: GuardReading, processes: [GuardProcess]?, known: Set<GuardOwner>, system: any GuardSystem
    ) -> [GuardAction] {
        let roots = GuardRoots.shared.identities(processes ?? []).filter { known.contains($0.value) }
        return engine.tick(reading, processes: processes, roots: roots, kore: getpid()) { system.link($0) }
    }

    private func knownOwners() -> Set<GuardOwner> {
        var out = Set(Self.chats.compactMap { $0.chat.map { GuardOwner.chat($0.id.uuidString) } })
        for (id, t) in Self.terminals where t.terminal != nil { out.insert(.terminal(id)) }
        return out
    }

    // MARK: Doing it

    private func perform(_ action: GuardAction, table: [GuardProcess]) {
        switch action {
        case .stop(let unit, let margins):
            let command = GuardLines.command(unit.named, arguments: system.arguments(unit.named.pid) ?? [])
            let line = GuardLines.stopped(command, unit: unit, margins: margins)
            UILog.event(reportOnly ? "guard-would-stop" : "guard-stop", fields(unit, margins, command))
            guard !reportOnly else { return }
            // The unit, and anything under its top (a launchd job's process is in the unit only).
            var targets = unit.isRoot ? [unit.top] : GuardDarwin.subtree(unit.top, in: table)
            if !unit.isRoot { for m in unit.members where !targets.contains(m) { targets.append(m) } }
            let system = system
            let grace = engine.thresholds.killGrace
            Task.detached(priority: .userInitiated) { system.end(targets, grace: grace) }
            switch unit.owner {
            case .chat(let id): chat(id)?.stopForResources(line: line, modelNote: GuardLines.modelNote(command, unit: unit))
            case .terminal(let id): Self.terminals[id]?.terminal?.showGuardLine("⚠ " + line)
            }
        case .notice(let unit, let margins):
            let command = GuardLines.command(unit.named, arguments: system.arguments(unit.named.pid) ?? [])
            UILog.event(reportOnly ? "guard-would-notice" : "guard-notice", fields(unit, margins, command))
            guard !reportOnly else { return }
            let line = GuardLines.notice(command, margins: margins)
            switch unit.owner {
            case .chat(let id): chat(id)?.noteResources(line)
            case .terminal(let id): Self.terminals[id]?.terminal?.showGuardLine(line)
            }
        case .docker(let margins):
            UILog.event("guard-docker", ["margins": "\(margins)", "report": reportOnly ? "yes" : nil])
            guard !reportOnly else { return }
            let chats = chatsRunningDocker(table)
            Task { [weak self] in
                let top = await Self.dockerTop()
                guard let self else { return }
                let line = "The Mac is about to run out of memory: Docker's \(top.map { "container `\($0.name)` (\($0.memory))" } ?? "VM") is growing. Kore doesn't stop containers."
                UILog.event("guard-docker-named", ["container": top?.name])
                for id in chats { self.chat(id)?.noteResources("⚠ " + line) }
            }
        case .notOurs(let margins):
            UILog.event("guard-not-ours", ["margins": "\(margins)"])
        }
    }

    private func fields(_ unit: GuardUnit, _ m: GuardMargins, _ command: String) -> KeyValuePairs<String, String?> {
        ["owner": "\(unit.owner)", "command": command, "pids": String(unit.members.count), "footprint": GuardLines.gb(unit.footprint),
         "growth": GuardLines.gb(unit.growth), "margins": "\(m)", "report": reportOnly ? "yes" : nil]
    }

    private func chat(_ id: String) -> Chat? { Self.chats.lazy.compactMap(\.chat).first { $0.id.uuidString == id } }

    /// Chats with a docker command under their CLI now: where the Docker line goes.
    private func chatsRunningDocker(_ table: [GuardProcess]) -> [String] {
        let roots = GuardRoots.shared.identities(table)
        let byPID = Dictionary(table.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var out: Set<String> = []
        for p in table where p.name == "docker" || p.name == "com.docker.cli" {
            var cur = p
            for _ in 0..<64 {
                if case .chat(let id)? = roots[cur.identity] { out.insert(id); break }
                guard let parent = byPID[cur.ppid] else { break }
                cur = parent
            }
        }
        return Array(out)
    }

    /// The container using the most memory, from `docker stats` (5 s at most).
    private static func dockerTop() async -> (name: String, memory: String)? {
        await Task.detached(priority: .utility) { () -> (name: String, memory: String)? in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["docker", "stats", "--no-stream", "--format", "{{.MemPerc}}\t{{.Name}}\t{{.MemUsage}}"]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = (env["PATH"] ?? "") + ":/usr/local/bin:/opt/homebrew/bin"
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return nil }
            let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timer)
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            timer.cancel()
            let rows = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line -> (Double, String, String)? in
                let f = line.split(separator: "\t").map(String.init)
                guard f.count == 3, let pct = Double(f[0].replacingOccurrences(of: "%", with: "")) else { return nil }
                return (pct, f[1], f[2].components(separatedBy: " / ").first ?? f[2])
            }
            return rows.max { $0.0 < $1.0 }.map { ($0.1, $0.2) }
        }.value
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
