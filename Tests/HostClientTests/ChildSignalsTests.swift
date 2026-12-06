import Foundation
import KoreCore
import Testing
#if canImport(Darwin)
import Darwin
#endif

/// kore-host ignores SIGTERM (it handles it itself) and its threads block signals; a child
/// started as Foundation starts one kept both, so SIGTERM never reached rsync, a CLI or the
/// reaper, and systemd's stop waited its whole 90 s (2026-12-05, mybox). Started through
/// kore-host's own binary (`Disclaim`), a child has every signal at its default.
@Suite("children's signals", .serialized)
struct ChildSignalsTests {
    /// Runs `argv` from a thread with SIGTERM blocked, in a process that ignores it, as the
    /// daemon's dispatch threads do: its exit status and how it ended.
    func run(_ argv: [String]) throws -> (status: Int32, reason: Process.TerminationReason) {
        var blocked = sigset_t()
        sigemptyset(&blocked)
        sigaddset(&blocked, SIGTERM)
        var old = sigset_t()
        pthread_sigmask(SIG_BLOCK, &blocked, &old)
        defer { pthread_sigmask(SIG_SETMASK, &old, nil) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        try process.run()
        process.waitUntilExit()
        return (process.terminationStatus, process.terminationReason)
    }

    @Test func aChildStartedThroughKoreHostStopsOnSIGTERM() throws {
        let host = try #require(BuiltProducts.path("kore-host"))
        let previous = signal(SIGTERM, SIG_IGN)
        defer { signal(SIGTERM, previous) }
        // It sends itself SIGTERM, then would exit 3.
        let script = ["/bin/sh", "-c", "kill -TERM $$; exit 3"]
        // Started directly by Linux's Foundation, SIGTERM is ignored there too and it carries on
        // (the box's bug); macOS's Foundation sets the child's signals to their defaults itself.
        let direct = try run(script)
        #if os(Linux)
        #expect(direct.status == 3 && direct.reason == .exit)
        #else
        #expect(direct.status == SIGTERM && direct.reason == .uncaughtSignal)
        #endif
        // Through kore-host: SIGTERM ends it.
        let through = try run([host, Disclaim.flag] + script)
        #expect(through.status == SIGTERM && through.reason == .uncaughtSignal)
    }
}
