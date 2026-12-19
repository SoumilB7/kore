import Foundation
import KoreCore

// A Codex command's item/completed can arrive after its turn ends; backgroundTerminals/list cpu/mem are null.
package struct CodexCommands {
    private struct Item {
        let command: String
        let cwd: String?
        let process: String
        let owner: AgentID
        let at: Date
    }

    private var running: [String: Item] = [:]
    private var rows: [String: (process: String, owner: AgentID, live: Bool)] = [:]
    private var listedProcesses: [String: ActiveCommand.Process] = [:]
    private var missing: [String: Int] = [:]
    private var stopAsked: Set<String> = []
    private var presumed: Set<String> = []
    private var turnOf: [String: TurnID] = [:]

    package func isRow(_ id: String) -> Bool { rows[id] != nil }

    package func live(of turns: Set<TurnID>) -> [(process: String, owner: AgentID)] {
        let inTurn = running.filter { turnOf[$0.key].map(turns.contains) == true }.map { ($0.key, $0.value.process, $0.value.owner) }
        let outlived = rows.filter { $0.value.live && turnOf[$0.key].map(turns.contains) == true }.map { ($0.key, $0.value.process, $0.value.owner) }
        return (inTurn + outlived).sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
    }

    var liveOwners: Set<AgentID> { Set(rows.values.filter(\.live).map(\.owner)) }

    var hasLive: Bool { rows.values.contains(where: \.live) }

    package func terminal(_ id: String) -> (process: String, owner: AgentID)? {
        rows[id].flatMap { $0.live ? ($0.process, $0.owner) : nil }
    }

    package mutating func started(_ item: CodexItem, agent: AgentID, turn: TurnID? = nil, at: Date) {
        guard item.type == "commandExecution", item.status == "inProgress", let process = item.raw["processId"]?.string else { return }
        turnOf[item.id] = turn
        running[item.id] = Item(
            command: CodexTranslator.command(item.raw) ?? item.command ?? "", cwd: item.raw["cwd"]?.string, process: process,
            owner: agent, at: at)
    }

    package mutating func completed(_ item: CodexItem, at: Date, into out: inout [ChatEvent]) {
        guard item.type == "commandExecution" else { return }
        running[item.id] = nil
        guard let row = rows[item.id] else { return }
        let state = Self.state(status: item.status, exit: item.exitCode, stopAsked: stopAsked.contains(item.id))
        if row.live { return end(item.id, state, at: at, into: &out) }
        if presumed.remove(item.id) != nil { out.append(.commandEnded(id: item.id, state, at: at)) }
    }

    package mutating func turnCompleted(agent: AgentID, folder: URL, at: Date, into out: inout [ChatEvent]) {
        for (id, item) in running.sorted(by: { $0.key < $1.key }) where item.owner == agent {
            running[id] = nil
            rows[id] = (item.process, item.owner, true)
            listedProcesses[id] = nil
            out.append(
                .commandStarted(
                    ActiveCommand(
                        id: id, kind: .shell, title: item.command, command: item.command, folder: item.cwd ?? folder.path,
                        startedAt: item.at, owner: item.owner, toolId: id, output: .stream, process: ActiveCommand.Process(id: item.process)))
            )
        }
    }

    package mutating func listed(_ terminals: [JSONValue], owner: AgentID, at: Date, into out: inout [ChatEvent]) {
        var seen: Set<String> = []
        for terminal in terminals {
            guard let id = terminal["itemId"]?.string, let row = rows[id], row.live else { continue }
            seen.insert(id)
            missing[id] = nil
            let process = ActiveCommand.Process(
                id: terminal["processId"]?.string ?? row.process, osPid: terminal["osPid"]?.int, cpuPercent: terminal["cpuPercent"]?.double,
                memoryKB: terminal["rssKb"]?.int)
            guard listedProcesses[id] != process else { continue }
            listedProcesses[id] = process
            rows[id] = (process.id, row.owner, true)
            out.append(.commandChanged(id: id, .process(process)))
        }
        for (id, row) in rows.sorted(by: { $0.key < $1.key }) where row.live && row.owner == owner && !seen.contains(id) {
            missing[id, default: 0] += 1
            if missing[id]! >= 2 { presume(id, at: at, into: &out) }
        }
    }

    mutating func stopRequested(_ id: String) { stopAsked.insert(id) }

    mutating func stopRefused(_ id: String) { stopAsked.remove(id) }

    package mutating func gone(_ id: String, at: Date, into out: inout [ChatEvent]) {
        guard rows[id]?.live == true else { return }
        presume(id, at: at, into: &out)
    }

    private mutating func presume(_ id: String, at: Date, into out: inout [ChatEvent]) {
        end(id, .ended, at: at, into: &out)
        presumed.insert(id)
    }

    mutating func endAll(at: Date, preserving observed: Set<String> = [], state: ActiveCommand.State = .ended, into out: inout [ChatEvent]) {
        running = running.filter { $0.value.owner.sub.map(observed.contains) == true }
        for (id, row) in rows.sorted(by: { $0.key < $1.key })
        where row.live && row.owner.sub.map(observed.contains) != true { end(id, state, at: at, into: &out) }
    }

    package mutating func replayed(_ item: CodexItem, turnStart: Date, turnDuration: Int?, owner: AgentID, folder: URL, into out: inout [ChatEvent]) {
        guard item.type == "commandExecution", let duration = item.raw["durationMs"]?.int, let turnDuration, duration > turnDuration,
            item.status != "declined", rows[item.id] == nil
        else { return }
        let command = CodexTranslator.command(item.raw) ?? item.command ?? ""
        rows[item.id] = (item.raw["processId"]?.string ?? "", owner, false)
        out.append(
            .commandStarted(
                ActiveCommand(
                    id: item.id, kind: .shell, title: command, command: command, folder: item.raw["cwd"]?.string ?? folder.path,
                    startedAt: turnStart, owner: owner, toolId: item.id, output: .none)))
        let state = item.status == "inProgress" ? .ended : Self.state(status: item.status, exit: item.exitCode, stopAsked: false)
        out.append(.commandEnded(id: item.id, state, at: turnStart.addingTimeInterval(Double(duration) / 1000)))
    }

    private mutating func end(_ id: String, _ state: ActiveCommand.State, at: Date, into out: inout [ChatEvent]) {
        guard let row = rows[id], row.live else { return }
        rows[id] = (row.process, row.owner, false)
        listedProcesses[id] = nil
        missing[id] = nil
        stopAsked.remove(id)
        out.append(.commandEnded(id: id, state, at: at))
    }

    // Codex marks a killed command (terminate or interrupt) as failed with exit -1.
    private static func state(status: String?, exit: Int?, stopAsked: Bool) -> ActiveCommand.State {
        if status == "completed" { return exit.map { $0 == 0 ? .completed : .failed(exit: $0) } ?? .completed }
        if exit == -1 { return .stopped(by: stopAsked ? .user : .unknown) }
        return exit == 0 ? .completed : .failed(exit: exit)
    }
}
