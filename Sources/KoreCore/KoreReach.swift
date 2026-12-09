import Foundation

public enum KoreReach {
    // This server's tools are pre-allowed in claude, so its name must not collide with a folder's .mcp.json.
    public static let server = "kore_app"

    public static let helper: URL? = {
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == "app" {
            let url = bundle.appendingPathComponent("Contents/Helpers/kore")
            return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        }
        guard let url = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("kore-command"),
            FileManager.default.isExecutableFile(atPath: url.path)
        else { return nil }
        return url
    }()

    public static let pathFolder: String? = {
        guard let helper else { return nil }
        let folder = helper.deletingLastPathComponent()
        if helper.lastPathComponent == "kore" { return folder.path }
        let linked = folder.appendingPathComponent("kore-path", isDirectory: true)
        let link = linked.appendingPathComponent("kore")
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != helper.path {
            try? FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: link)
            guard (try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)) != nil else { return nil }
        }
        return linked.path
    }()

    public struct Server: Sendable, Equatable {
        public var command: URL?
        public var arguments: [String]
        public var pathFolder: String?
        public var instructions: String
        public var variables: [String: String]
        public var approved: Bool
        // Any same-user process can read /proc/<pid>/environ on Linux; keep the pass out of the environment there.
        public var passInEnvironment = true

        public init(command: URL?, arguments: [String], pathFolder: String?, instructions: String, variables: [String: String], approved: Bool = false) {
            self.command = command
            self.arguments = arguments
            self.pathFolder = pathFolder
            self.instructions = instructions
            self.variables = variables
            self.approved = approved
        }
    }

    public static var mac: Server {
        Server(command: helper, arguments: ["mcp"], pathFolder: pathFolder, instructions: instructions, variables: socket.map { ["KORE_AGENT_SOCKET": $0] } ?? [:])
    }

    static func claudeArguments(_ server: Server = mac) -> [String] {
        guard let command = server.command else { return [] }
        let config: [String: Any] = ["mcpServers": [Self.server: ["type": "stdio", "command": command.path, "args": server.arguments]]]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes]) else { return [] }
        return ["--mcp-config", String(decoding: data, as: UTF8.self), "--allowedTools", "mcp__\(Self.server)"]
    }

    public static func claudeLaunchArguments(instructions other: String?, server: Server = mac) -> [String] {
        claudeArguments(server) + ["--append-system-prompt", instructions(with: other, server)]
    }

    package static var defaultDirectory: URL { KoreFolders.support.appendingPathComponent("agent", isDirectory: true) }

    nonisolated(unsafe) public static var socket: String? =
        KoreFolders.isOwner ? nil : defaultDirectory.appendingPathComponent("kore.sock").path

    public static func variables(pass: String) -> [String: String] {
        var variables = ["KORE_AGENT_PASS": pass]
        if let socket { variables["KORE_AGENT_SOCKET"] = socket }
        return variables
    }

    public static func variables(pass: String, server: Server) -> [String: String] {
        server.passInEnvironment ? server.variables.merging(["KORE_AGENT_PASS": pass]) { $1 } : server.variables
    }

    public static let forwarded = ["KORE_AGENT_PASS", "KORE_AGENT_SOCKET"]
    public static let chatVariable = "KORE_AGENT_CHAT"

    // Agent credentials must never reach a terminal's shell: anything it runs would pass as that chat's agent.
    public static let agentPrefix = "KORE_AGENT_"

    static func isAgentCredential(_ name: String) -> Bool { name.hasPrefix(agentPrefix) }

    public static func withoutAgentCredentials(_ env: [String: String]) -> [String: String] {
        env.filter { !isAgentCredential($0.key) }
    }

    public static func dropInheritedAgentCredentials() {
        for name in ProcessInfo.processInfo.environment.keys where isAgentCredential(name) { unsetenv(name) }
    }

    static let installVariables: Set<String> = [
        "KORE_BUILD_SHA", "KORE_SOURCE_COMMIT", "KORE_RELEASE_TAG", "KORE_SIGN_IDENTITY", "KORE_RELEASES",
        "KORE_RELEASE_KEY", "KORE_REPO", "KORE_DIR", "KORE_APP", "KORE_FORCE", "KORE_NO_BUILD", "KORE_NO_OPEN",
    ]

    public static func isDevRun(_ environment: [String: String]) -> Bool {
        environment.keys.contains { $0.hasPrefix("KORE_") && !forwarded.contains($0) && $0 != chatVariable && !installVariables.contains($0) }
    }

    public static func codexArguments(_ server: Server = mac) -> [String] {
        guard let command = server.command, let path = tomlString(command.path),
            let args = try? JSONSerialization.data(withJSONObject: server.arguments, options: [.withoutEscapingSlashes])
        else { return [] }
        let names = (forwarded + server.variables.keys.filter { !forwarded.contains($0) }.sorted()).compactMap(tomlString).joined(separator: ",")
        return [
            "-c", "mcp_servers.\(Self.server).command=\(path)",
            "-c", "mcp_servers.\(Self.server).args=\(String(decoding: args, as: UTF8.self))",
            "-c", "mcp_servers.\(Self.server).env_vars=[\(names)]",
            "-c", "mcp_servers.\(Self.server).tool_timeout_sec=345",
        ] + (server.approved ? ["-c", #"mcp_servers.\#(Self.server).default_tools_approval_mode="approve""#] : [])
    }

    static func tomlString(_ text: String) -> String? {
        (try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes]))
            .map { String(String(decoding: $0, as: UTF8.self).dropFirst().dropLast()) }
    }

    public static let instructions = """
        You are running inside Kore, a Mac app that shows this chat as a tab. Kore gives you `kore` tools \
        (and a `kore` command on PATH) to act on Kore itself: kore_new_chat opens a new tab with a claude \
        or codex chat (model, mode, first message), kore_send sends a message to another chat, \
        kore_list_chats and kore_read_chat read chats, kore_set_model changes this chat's model, and more. \
        Ordinary coding needs none of them. Use them when the user asks for something in Kore, such as \
        another tab or agent. They work only while the user has Arsenal on for this chat, at a tier that \
        covers the request (Read, Window, Workspace, Device); otherwise a tool answers how the user turns it on: tell the user that. \
        kore_remind on this chat works with Arsenal off: a timer for the user to come back to it. Never \
        run the claude or codex CLI yourself in place of a Kore chat.
        """

    public static func instructions(with other: String?, _ server: Server = mac) -> String {
        guard let other, !other.isEmpty else { return server.instructions }
        return other + "\n\n" + server.instructions
    }

    public static func note(tier: String?, chat short: String) -> String {
        guard let tier else { return "\(notePrefix) Arsenal is now off for this chat (\(short)): the kore tools won't act until the user turns it on." }
        return "\(notePrefix) Arsenal is now \(tier) for this chat (\(short)): the kore tools act within that tier."
    }

    static let notePrefix = "Kore note:"

    public static func isNote(_ text: String) -> Bool { text.hasPrefix(notePrefix) }

    public static func environment(_ resolved: [String: String], _ extra: [String: String], pathFirst: String?) -> [String: String] {
        var environment = resolved.merging(extra) { $1 }
        if let pathFirst {
            let rest = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0 != pathFirst }
            environment["PATH"] = ([pathFirst] + rest).joined(separator: ":")
        }
        return environment
    }
}
