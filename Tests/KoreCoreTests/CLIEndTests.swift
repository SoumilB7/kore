import Foundation
import Testing

@testable import KoreCore

// On Linux, FileHandle.close() from its own readabilityHandler waits on that queue; libdispatch traps (SIGILL).
@Suite("cli end")
struct CLIEndTests {
    private func openDescriptors() -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []).count
    }

    @Test func cLIsEndingAtOnceCloseTheirPipesWithoutTrapping() async throws {
        let processes = await withTaskGroup(of: StdioProcess?.self) { group -> [StdioProcess] in
            for n in 0..<8 {
                group.addTask {
                    guard
                        let io = try? StdioProcess(
                            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo out\(n); echo err\(n) >&2"], cwd: nil,
                            environment: ProcessInfo.processInfo.environment)
                    else { return nil }
                    var status: Int32?
                    for await output in io.output { if case .exited(let code) = output { status = code } }
                    #expect(status == 0)
                    io.close()
                    return io
                }
            }
            var all: [StdioProcess] = []
            for await io in group { if let io { all.append(io) } }
            return all
        }
        #expect(processes.count == 8)
        var waited = 0
        while processes.contains(where: { $0.readEndsClosed < 2 }), waited < 3000 {
            try await Task.sleep(for: .milliseconds(50))
            waited += 50
        }
        #expect(processes.allSatisfy { $0.readEndsClosed == 2 }, "\(processes.map(\.readEndsClosed))")
    }

    @Test func aReadEndClosedFromItsOwnHandlerAtEOF() async throws {
        let pipe = Pipe()
        let (ended, end) = AsyncStream<Void>.makeStream()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            guard handle.availableData.isEmpty else { return }
            handle.readabilityHandler = nil
            StdioProcess.closeAfterHandler(handle)
            end.finish()
        }
        try pipe.fileHandleForWriting.write(contentsOf: Data("x\n".utf8))
        try pipe.fileHandleForWriting.close()
        for await _ in ended {}
        try await Task.sleep(for: .milliseconds(100))
    }
}
