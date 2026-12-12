import Foundation
import KoreCore

package struct SessionLog: Sendable {
    package let log: KoreLog

    package init(_ log: KoreLog = .named("sessions")) { self.log = log }

    package static let shared = SessionLog()

    package func started(_ cli: String, chat: String?, pid: Int32?, launch: String) {
        log.write("started", ["cli": cli, "chat": chat ?? "-", "pid": pid.map(String.init) ?? "-", "launch": launch])
    }

    func waitedOut(_ cli: String, chat: String?, _ time: Duration) {
        guard time > .zero else { return }
        log.write("waited-out", ["cli": cli, "chat": chat ?? "-", "ms": String(Int(time / .milliseconds(1)))])
    }

    package func startFailed(_ cli: String, chat: String?, launch: String, error: Error) {
        log.write(.error, "start-failed", ["cli": cli, "chat": chat ?? "-", "launch": launch, "cause": Self.cause(error)])
    }

    package static func cause(_ error: Error) -> String {
        switch error {
        case CLIExecutable.Failure.notFound: "missing"
        case let exited as CLIExecutable.ExitedAtStart: "exited-\(exited.status)"
        case is PendingCLIShutdown: "stopping"
        case is CancellationError: "cancelled"
        case CodexAppServer.Failure.rpc: "refused"
        case ClaudeSession.Failure.controlError: "refused"
        case ClaudeSession.Failure.notRunning, CodexAppServer.Failure.notRunning: "not-running"
        case is POSIXError, is CocoaError: "spawn"
        default: (error as NSError).domain == NSPOSIXErrorDomain ? "spawn" : "other"
        }
    }

    package func exited(
        _ cli: String, chat: String?, pid: Int32?, end: ProcessEnd?, reported: Int32, asked: Bool, stderr: (reason: String, bytes: Int)? = nil
    ) {
        let field: (key: String, value: String) = end?.field ?? ("status", String(reported))
        log.write(
            "exited",
            [
                "cli": cli, "chat": chat ?? "-", "pid": pid.map(String.init) ?? "-", field.key: field.value, "asked": asked ? "yes" : "no",
                "stderr": stderr?.reason, "stderr_bytes": stderr.map { String($0.bytes) },
            ])
    }

    package func closing(_ cli: String, chat: String?, reason: String) {
        log.write("closing", ["cli": cli, "chat": chat ?? "-", "reason": reason])
    }

    package func window(_ event: String, folder: URL, tabs: Int) {
        log.write("window-\(event)", ["folder": folder.lastPathComponent, "tabs": String(tabs)])
    }

    package func shown(_ cli: String, chat: String?, rows: Int, held: Int, late: Bool = false) {
        log.write("shown", ["cli": cli, "chat": chat ?? "-", "rows": String(rows), "held": String(held), "late": late ? "yes" : nil])
    }

    package func turn(_ tally: TurnTally, _ cli: String, chat: String?, model: String?, outcome: String, ms: Int) {
        let failed = !["completed", "interrupted"].contains(outcome)
        log.write(
            failed ? .warn : .info, "turn",
            [
                "id": tally.id, "chat": chat ?? "-", "cli": cli, "model": model, "outcome": outcome, "dur_ms": String(ms),
                "tools": String(tally.tools), "agents": String(tally.agents),
                "in_tok": tally.counted ? String(tally.input) : nil, "out_tok": tally.counted ? String(tally.output) : nil,
                "cache_tok": tally.counted && tally.cached > 0 ? String(tally.cached) : nil,
            ])
    }

    package func connection(_ cli: String, chat: String?, state: String, attempt: String? = nil, quiet: Int? = nil) {
        log.write(
            state == "ok" ? .info : .warn, "connection",
            ["cli": cli, "chat": chat ?? "-", "turn": LogTurns.turn(chat), "state": state, "attempt": attempt, "quiet": quiet.map(String.init)])
    }

    package func rescue(_ cli: String, chat: String?, action: String) {
        log.write(.warn, "rescue", ["cli": cli, "chat": chat ?? "-", "turn": LogTurns.turn(chat), "action": action])
    }

    package func queue(_ event: String, _ cli: String, chat: String?, id: String, via: String) {
        log.write("queue-\(event)", ["cli": cli, "chat": chat ?? "-", "id": id, "via": via])
    }

    package func remote(_ cli: String, chat: String?, on: Bool) {
        log.write("remote-control", ["cli": cli, "chat": chat ?? "-", "on": on ? "yes" : "no"])
    }

    package func compaction(_ cli: String, chat: String?, _ what: String) {
        log.write("compaction", ["cli": cli, "chat": chat ?? "-", "turn": LogTurns.turn(chat), "what": what])
    }

    package func relaunch(_ cli: String, chat: String?, reason: String) {
        log.write("relaunch", ["cli": cli, "chat": chat ?? "-", "reason": reason])
    }

    func replayStart(_ cli: String, chat: String?, read: String) {
        log.write("replay-start", ["cli": cli, "chat": chat ?? "-", "read": read])
    }

    func replayEnd(
        _ cli: String, chat: String?, read: String, lines: Int, bytes: UInt64?, ms: Double, shown: Double? = nil,
        corrected: Bool = false
    ) {
        log.write(
            "replay-end",
            [
                "cli": cli, "chat": chat ?? "-", "read": read, "lines": String(lines), "bytes": bytes.map(String.init),
                "ms": String(Int(ms.rounded())), "shown_ms": shown.map { String(Int($0.rounded())) },
                "corrected": corrected ? "yes" : nil,
            ])
    }
}

package struct TurnTally: Sendable {
    package let id: String
    package let started: Date
    package var tools = 0
    package var agents = 0
    package var input = 0
    package var output = 0
    package var cached = 0
    package var counted = false

    package init(id: String = LogTurns.make(), started: Date = Date()) {
        self.id = id
        self.started = started
    }

    package mutating func count(_ event: ChatEvent) {
        switch event {
        case .toolStarted: tools += 1
        case .agentSpawned: agents += 1
        case .requestUsage(let usage):
            counted = true
            input += usage.input
            output += usage.output
            cached += usage.cacheRead
        default: break
        }
    }
}

package enum LogTurns {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var running: [String: String] = [:]

    package static func make() -> String { String(format: "%06x", UInt32.random(in: 0...0xFF_FFFF)) }

    package static func set(_ turn: String?, chat: String?) {
        guard let chat else { return }
        lock.withLock { running[chat] = turn }
    }

    package static func turn(_ chat: String?) -> String? {
        guard let chat else { return nil }
        return lock.withLock { running[chat] }
    }
}

// Never log CLI stderr text: it can hold prompts, file contents, paths or tokens.
struct StderrTail {
    package static let limit = 600
    package private(set) var text = ""
    package private(set) var bytes = 0

    package mutating func append(_ more: String) {
        bytes += more.utf8.count
        text += more
        if text.utf8.count > Self.limit * 2 { text = String(text.suffix(Self.limit)) }
    }

    package mutating func take() -> (reason: String, bytes: Int)? {
        defer { (text, bytes) = ("", 0) }
        guard bytes > 0 else { return nil }
        return (Self.reason(text.lowercased()), bytes)
    }

    package static func reason(_ text: String) -> String {
        let kinds: [(String, [String])] = [
            ("auth", ["unauthorized", "401", "403", "not logged in", "log in", "login", "oauth", "api key", "credential", "token expired"]),
            ("limit", ["rate limit", "429", "usage limit", "quota", "overloaded", "529"]),
            ("network", ["econnreset", "econnrefused", "etimedout", "enotfound", "network", "socket", "timed out", "dns", "certificate"]),
            ("crash", ["panic", "fatal", "segmentation", "abort", "uncaught", "traceback", "stack trace", "out of memory"]),
        ]
        return kinds.first { $0.1.contains(where: text.contains) }?.0 ?? "unknown"
    }
}
