import Foundation
import KoreCore
import Testing
#if canImport(Darwin)
import Darwin
#endif

@Suite("children's signals", .serialized)
struct ChildSignalsTests {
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
        let script = ["/bin/sh", "-c", "kill -TERM $$; exit 3"]
        // Linux Foundation children inherit ignored/blocked SIGTERM; macOS Foundation resets child signals to default.
        let direct = try run(script)
        #if os(Linux)
        #expect(direct.status == 3 && direct.reason == .exit)
        #else
        #expect(direct.status == SIGTERM && direct.reason == .uncaughtSignal)
        #endif
        let through = try run([host, Disclaim.flag] + script)
        #expect(through.status == SIGTERM && through.reason == .uncaughtSignal)
    }
}
