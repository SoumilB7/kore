import Foundation
import Testing

@testable import KoreCore

@Suite("box stall")
struct BoxStallTests {
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kore-stall-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("repo"), withIntermediateDirectories: true)
        return root
    }

    @Test func aLongIgnoreFileOverManyPathsStaysFast() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        var lines = (0..<4800).map { ".venv/lib/site-packages/pkg\($0)/out/_next/" }
        lines += ["*.pyc", "build/", "**/cache/*.tmp", "*.log", "!keep.log", "projects/p3/secret.txt"]
        try lines.joined(separator: "\n").write(to: root.appendingPathComponent("repo/.gitignore"), atomically: true, encoding: .utf8)
        let tree = SyncTree(root: root)
        let paths = (0..<15_000).map { "repo/projects/p\($0 % 50)/src/mod\($0 % 300)/deep/file\($0).py" }
        let start = threadCPU()
        let left = paths.filter(tree.ignored).count
        let took = threadCPU() - start
        #expect(left == 0)
        #expect(took < .seconds(2), "took \(took)")

        #expect(tree.ignored("repo/.venv/lib/site-packages/pkg7/out/_next/x.js"))
        #expect(tree.ignored("repo/a/b.pyc"))
        #expect(tree.ignored("repo/build/out.bin"))
        #expect(tree.ignored("repo/x/cache/y.tmp"))
        #expect(tree.ignored("repo/debug.log"))
        #expect(!tree.ignored("repo/keep.log"))
        #expect(tree.ignored("repo/projects/p3/secret.txt"))
        #expect(!tree.ignored("repo/projects/p3/public.txt"))
        #expect(tree.ignored("repo/.venv/lib/site-packages/pkg7/out/next.js"))
        #expect(tree.ignored("repo/.git/config"))

        try "*.py\n".write(to: root.appendingPathComponent("repo/.gitignore"), atomically: true, encoding: .utf8)
        tree.forget("repo/.gitignore")
        #expect(tree.ignored(paths[0]))
        #expect(!tree.ignored("repo/projects/p3/secret.txt"))
        #expect(tree.ignored("repo/build/out.bin"))
    }

    @Test func theCLIsTempFolder() throws {
        #if canImport(Darwin)
        #expect(ClaudeHistory.tempRoot([:]).path == "/private/tmp")
        #else
        #expect(ClaudeHistory.tempRoot([:]).path == "/tmp")
        #endif
        // The claude CLI takes its temp folder from CLAUDE_CODE_TMPDIR, not TMPDIR.
        #expect(ClaudeHistory.tempRoot(["TMPDIR": "/var/empty"]).path == ClaudeHistory.tempRoot([:]).path)
        let own = try folder()
        defer { try? FileManager.default.removeItem(at: own) }
        let real = realpath(own.path, nil).map { defer { free($0) }; return String(cString: $0) } ?? own.path
        #expect(ClaudeHistory.tempRoot(["CLAUDE_CODE_TMPDIR": own.path]).path == real)
        let file = ClaudeHistory.taskOutput(task: "b1", sessionId: "s1", in: own, environment: ["CLAUDE_CODE_TMPDIR": own.path])
        #expect(file.path.hasPrefix(real + "/claude-\(getuid())/"))
        #expect(file.path.hasSuffix("/s1/tasks/b1.output"))
    }

    @Test func aCLIsEndReachesItsReaderAndLeavesNoDescriptor() async throws {
        var processes: [StdioProcess] = []
        for _ in 0..<12 {
            let io = try StdioProcess(
                executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo hi; echo oops >&2"], cwd: nil,
                environment: ProcessInfo.processInfo.environment)
            var lines: [String] = []
            var status: Int32?
            for await output in io.output {
                switch output {
                case .line(let line): lines.append(String(decoding: line, as: UTF8.self))
                case .exited(let code): status = code
                case .stderr: break
                }
            }
            #expect(lines == ["hi"])
            #expect(status == 0)
            io.close()
            processes.append(io)
        }
        var waited = 0
        while processes.contains(where: { $0.readEndsClosed < 2 }), waited < 3000 {
            try await Task.sleep(for: .milliseconds(50))
            waited += 50
        }
        #expect(processes.allSatisfy { $0.readEndsClosed == 2 }, "\(processes.map(\.readEndsClosed))")
    }

}

func threadCPU() -> Duration {
    var now = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now)
    return .seconds(Int64(now.tv_sec)) + .nanoseconds(Int64(now.tv_nsec))
}
