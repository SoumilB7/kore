import AgentTools
import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// RC1 (Edge Cases link-security LS3-1a, 2026-12-04): kore-host knows which chat a call on its
/// agent socket comes from by the calling process (it runs under that chat's CLI), never by a
/// pass: every process of the box's user could read a chat's pass from its CLI's environment
/// (/proc/<pid>/environ) and call as that chat, with that chat's Arsenal tier on the Mac.
extension HostToolTests {
    /// `kore-host`, built beside the test bundle (a test dependency).
    nonisolated static let koreHost: URL? = {
        let url = Bundle(for: CallerMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("kore-host")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }()

    /// `kore-host kore chats` with `env`, in a real process: under a shell registered as `root`'s
    /// CLI (`GuardRoots`, as kore-host registers each chat's) when given, else on its own. Its
    /// exit code and what it said.
    nonisolated func call(as root: GuardOwner?, _ env: [String: String]) async throws -> (Int32, String) {
        let binary = try #require(Self.koreHost)
        return try await Task.detached {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            // Waits for its go, so it's registered before its child asks; the child is the caller.
            shell.arguments = ["-c", "read go; \"$0\" kore ls 2>&1; echo \"exit=$?\"", binary.path]
            shell.environment = env
            let input = Pipe(), output = Pipe()
            shell.standardInput = input
            shell.standardOutput = output
            try shell.run()
            if let root { GuardRoots.shared.register(shell.processIdentifier, start: GuardHere.process(shell.processIdentifier)?.start, owner: root) }
            defer { GuardRoots.shared.ended(shell.processIdentifier) }
            input.fileHandleForWriting.write(Data("go\n".utf8))
            let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            shell.waitUntilExit()
            let code = said.components(separatedBy: "exit=").last.flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? -1
            return (code, said)
        }.value
    }

    @Test func aCallIsTheChatWhoseCLIItRunsUnderNotWhoseSecretItHolds() async throws {
        let made = Made()
        let (rig, grant, hc) = try rig(made)
        defer { rig.finish() }
        rig.host.callerChat = { pid, _ in HostDaemon.chatByAncestry(pid) }  // the daemon's own credential
        let other = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku"))
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await send(client, hc, "one", arsenal: "drive").ok)
        #expect(try await send(client, other, "two", arsenal: "drive").ok)
        let me = try #require(hc.chat), sibling = try #require(other.chat)
        let env = ["KORE_AGENT_SOCKET": rig.paths.agentSocket.path, KoreReach.chatVariable: hc.id, "PATH": "/usr/bin:/bin"]

        // The CLI's own environment holds no pass now: nothing to read from /proc/<pid>/environ.
        let server = try #require(made.backends.first?.options.agentServer)
        #expect(KoreReach.variables(pass: me.agentPass, server: server)["KORE_AGENT_PASS"] == nil)

        // A process outside every chat's CLI, holding the chat's real pass: refused.
        let (outsider, said) = try await call(as: nil, env.merging(["KORE_AGENT_PASS": me.agentPass]) { $1 })
        #expect(outsider != 0 && said.contains("isn't one of kore-host's chats"), "\(said)")
        // Under the other chat's CLI, asking as this one (with its pass): refused.
        let (sideways, _) = try await call(as: .chat(sibling.id.uuidString), env.merging(["KORE_AGENT_PASS": me.agentPass]) { $1 })
        #expect(sideways != 0)
        #expect(calls(client).isEmpty)

        // Under this chat's CLI, with no pass at all: its call reaches the Mac.
        async let mine = call(as: .chat(me.id.uuidString), env)
        try await until { !calls(client).isEmpty }
        let asked = try #require(calls(client).first)
        #expect(asked.chatId == hc.id && asked.tool == "kore_list_chats")
        client.send(BoxToolResult(id: asked.id, ok: true, text: #"{"chats":[]}"#))
        #expect(try await mine.0 == 0)
    }
}

private final class CallerMarker {}
