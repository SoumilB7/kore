import Foundation
import KoreCore
import Observation
import src

/// kore-host guards its own box (owner 2026-12-03: the Mac doesn't own a box): when a box
/// chat's or box terminal's command is about to run the box out of memory, the box ends that
/// command's tree by the Mac's signature and ladder (`GuardEngine`, read from /proc by
/// `GuardLinux`), stops the chat's turn, and tells its model with the next message. The Mac only
/// shows what the box says: the ⚠ line (a notice in the chat's log) and ⚠ on the tab.
///
/// Cost: nothing runs while no box chat has work and no box terminal is open; armed, one tick
/// every 2 s reads /proc on a utility task.
@MainActor
package final class HostResourceGuard {
    package private(set) static var current: HostResourceGuard?

    package private(set) var engine: GuardEngine
    private let system: any GuardSystem
    private let chats: () -> [Chat]
    private let terminals: () -> [String]
    private let showOnTerminal: (String, String) -> Void
    /// Where an ending runs (SIGTERM, then SIGKILL after the grace: it blocks): off main; tests
    /// run it in place, so the next reading already has the tree gone.
    private let ending: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let tick: Duration
    private let origin = ContinuousClock.now
    private var loop: Task<Void, Never>?
    private var tracking = 0
    private var working = false

    /// `chats`: the box's live chats; `terminals`: its open terminals' ids; `showOnTerminal`: a
    /// line into a terminal (id, line).
    package init(system: any GuardSystem, ram: Int64, tick: Duration = .seconds(2), chats: @escaping () -> [Chat],
                 terminals: @escaping () -> [String], showOnTerminal: @escaping (String, String) -> Void,
                 ending: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { end in Task.detached(priority: .userInitiated) { end() } }) {
        self.system = system
        self.tick = tick
        self.chats = chats
        self.terminals = terminals
        self.showOnTerminal = showOnTerminal
        self.ending = ending
        engine = GuardEngine(GuardThresholds(ram: ram))
    }

    /// The box's guard, made as kore-host starts (on Linux; the Mac runs its own for its own).
    static func start(daemon: HostDaemon) {
        #if !canImport(Darwin)
        guard current == nil else { return }
        let linux = LinuxGuardSystem()
        let made = HostResourceGuard(
            system: linux, ram: linux.linux.ram, chats: { [weak daemon] in daemon?.chats.compactMap(\.chat) ?? [] },
            terminals: { [weak daemon] in daemon?.terminals.ids ?? [] },
            showOnTerminal: { [weak daemon] id, line in daemon?.terminals.showGuardLine(id, line) })
        current = made
        made.track()
        HostJournal.note("guard start", ["ram": GuardLines.gb(made.engine.thresholds.ram)])
        #endif
    }

    /// Reads the chats' work again whenever it changes (a chat went live, or a terminal opened).
    package func track() {
        tracking &+= 1
        let generation = tracking
        let live = chats()
        working = withObservationTracking { live.contains { $0.hasWork } } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.tracking == generation else { return }
                self.track()
            }
        }
        arm()
    }

    private var armed: Bool { working || !terminals().isEmpty }

    private func arm() {
        guard armed, loop == nil else { return }
        loop = Task { [weak self] in
            while let self, !Task.isCancelled {
                let at = (ContinuousClock.now - self.origin).seconds
                let system = self.system
                let (reading, processes) = await Task.detached(priority: .utility) { (system.reading(at: at), system.processes()) }.value
                self.decide(reading, processes: processes)
                if !self.armed {
                    self.engine.disarm()
                    break
                }
                try? await Task.sleep(for: self.tick)
            }
            self?.loop = nil
        }
    }

    /// The engine's decisions for one reading, and doing them (tests call it with made-up readings).
    @discardableResult
    package func decide(_ reading: GuardReading, processes: [GuardProcess]?) -> [GuardAction] {
        var known = Set(chats().map { GuardOwner.chat($0.id.uuidString) })
        for id in terminals() { known.insert(.terminal(id)) }
        let roots = GuardRoots.shared.identities(processes ?? []).filter { known.contains($0.value) }
        let system = system
        let actions = engine.tick(reading, processes: processes, roots: roots, kore: getpid()) { system.link($0) }
        for action in actions { perform(action, table: processes ?? []) }
        return actions
    }

    private func perform(_ action: GuardAction, table: [GuardProcess]) {
        switch action {
        case .stop(let unit, let margins):
            let command = GuardLines.command(unit.named, arguments: system.arguments(unit.named.pid) ?? [])
            let line = GuardLines.stopped(command, unit: unit, margins: margins, on: GuardLines.box)
            HostJournal.note("guard stop", ["owner": "\(unit.owner)", "command": command, "footprint": GuardLines.gb(unit.footprint), "margins": "\(margins)"])
            var targets = unit.isRoot ? [unit.top] : GuardLinux.subtree(unit.top, in: table)
            if !unit.isRoot { for m in unit.members where !targets.contains(m) { targets.append(m) } }
            let system = system
            let grace = engine.thresholds.killGrace
            let ends = targets
            ending { system.end(ends, grace: grace) }
            switch unit.owner {
            case .chat(let id): chat(id)?.stopForResources(line: line, modelNote: GuardLines.modelNote(command, unit: unit, on: GuardLines.box), on: GuardLines.box)
            case .terminal(let id): showOnTerminal(id, "⚠ " + line)
            }
        case .notice(let unit, let margins):
            let command = GuardLines.command(unit.named, arguments: system.arguments(unit.named.pid) ?? [])
            HostJournal.note("guard notice", ["owner": "\(unit.owner)", "command": command, "margins": "\(margins)"])
            let line = GuardLines.notice(command, margins: margins, on: GuardLines.box)
            switch unit.owner {
            case .chat(let id): chat(id)?.noteResources(line)
            case .terminal(let id): showOnTerminal(id, line)
            }
        case .docker(let margins):
            // Containers are never stopped; the box's journal says it.
            HostJournal.note("guard docker", ["margins": "\(margins)"])
        case .notOurs(let margins):
            HostJournal.note("guard not ours", ["margins": "\(margins)"])
        }
    }

    private func chat(_ id: String) -> Chat? { chats().first { $0.id.uuidString == id } }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
