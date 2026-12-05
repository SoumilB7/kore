import Foundation

/// What every chat's CLI starts with so its agent can use Kore through Arsenal
/// (`z-docs/agent-protocol.md`): the `kore` MCP server, given per launch and written nowhere
/// (claude `--mcp-config`, codex `-c mcp_servers.kore_app…`); a short instruction saying it's there;
/// and `kore` on the PATH of the CLI's shell. What it may do is decided per call by the chat's
/// Arsenal tier in Kore: the server has no more power than the socket gives its chat.
public enum KoreReach {
    /// The MCP server's name, so its tools are `mcp__kore_app__…` to claude: one a folder's own
    /// `.mcp.json` is unlikely to use, since claude's tools are allowed by it.
    public static let server = "kore_app"

    /// `Kore.app/Contents/Helpers/kore`; in a development build, `kore-command` beside the app's
    /// binary. Nil when neither is there.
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

    /// A folder whose `kore` is the helper, for the front of the CLI's PATH: the bundle's Helpers;
    /// in a development build, `kore-path` beside the binary, holding a link named `kore`.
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

    /// Where a chat's MCP server comes from: the Mac's `kore mcp` (`mac`), or a box's `kore-host mcp`,
    /// which kore-host gives a box chat whose Arsenal is on.
    public struct Server: Sendable, Equatable {
        public var command: URL?
        public var arguments: [String]
        /// At the front of the CLI's PATH (a folder whose `kore` is the helper); nil for none.
        public var pathFolder: String?
        /// Told to the agent at launch.
        public var instructions: String
        /// The CLI's variables besides the pass (the socket; on a box, the chat's id).
        public var variables: [String: String]
        /// Its tools run without the CLI asking first: Kore decides each call by the chat's tier.
        /// (Claude's are always allowed; Codex asks outside Full access, the only mode the Mac's
        /// Codex chats have Arsenal in, and a box's Codex chats have it in any mode.)
        public var approved: Bool
        /// The chat's pass goes in the CLI's environment (the Mac's `kore mcp`). kore-host's
        /// doesn't: its agent socket knows a chat by the caller's process (`HostDaemon.callerChat`),
        /// and an environment is readable by every process of the user (/proc/<pid>/environ).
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

    /// The Mac's: the helper's `kore mcp`, `kore` on PATH, and the socket when it isn't the default.
    public static var mac: Server {
        Server(command: helper, arguments: ["mcp"], pathFolder: pathFolder, instructions: instructions, variables: socket.map { ["KORE_AGENT_SOCKET": $0] } ?? [:])
    }

    /// claude's: the server inline (its environment, the chat's pass with it, is the CLI's), and its
    /// tools allowed without a card: each call is checked against the chat's tier in Kore.
    public static func claudeArguments(_ server: Server = mac) -> [String] {
        guard let command = server.command else { return [] }
        let config: [String: Any] = ["mcpServers": [Self.server: ["type": "stdio", "command": command.path, "args": server.arguments]]]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes]) else { return [] }
        return ["--mcp-config", String(decoding: data, as: UTF8.self), "--allowedTools", "mcp__\(Self.server)"]
    }

    /// Everything a claude chat launches with for Kore: the server, and the instructions with an
    /// imported chat's (`other`) in one appended prompt.
    public static func claudeLaunchArguments(instructions other: String?, server: Server = mac) -> [String] {
        claudeArguments(server) + ["--append-system-prompt", instructions(with: other, server)]
    }

    /// The agent socket's folder unless a host sets another: `agent` in Kore's (`KoreFolders`).
    package static var defaultDirectory: URL { KoreFolders.support.appendingPathComponent("agent", isDirectory: true) }

    /// The agent socket when Kore uses one other than `kore`'s default (a storyline's, or any
    /// process but the owner's Kore): the CLI's shell and its `kore mcp` are told of it.
    nonisolated(unsafe) public static var socket: String? =
        KoreFolders.isOwner ? nil : defaultDirectory.appendingPathComponent("kore.sock").path

    /// A chat's variables: its pass, and the socket when it isn't the default.
    public static func variables(pass: String) -> [String: String] {
        var variables = ["KORE_AGENT_PASS": pass]
        if let socket { variables["KORE_AGENT_SOCKET"] = socket }
        return variables
    }

    /// A chat's variables for `server`: its pass and the server's own.
    public static func variables(pass: String, server: Server) -> [String: String] {
        server.passInEnvironment ? server.variables.merging(["KORE_AGENT_PASS": pass]) { $1 } : server.variables
    }

    /// The pass and a test's socket go by name (`env_vars`), never on a command line.
    public static let forwarded = ["KORE_AGENT_PASS", "KORE_AGENT_SOCKET"]
    /// On a box, the chat's id goes with its pass.
    public static let chatVariable = "KORE_AGENT_CHAT"

    /// Every agent credential's name starts so (the pass, the socket, a box chat's id): only a
    /// chat's own CLI holds them, set where Kore starts it. Kore and kore-host drop any they
    /// inherited at launch (`dropInheritedAgentCredentials`), and a terminal's shell never gets
    /// them (`CLIExecutable.withoutHostSession`): a shell, or what it runs, would pass as that
    /// chat's agent (Edge Cases, 2026-12-04).
    public static let agentPrefix = "KORE_AGENT_"

    public static func isAgentCredential(_ name: String) -> Bool { name.hasPrefix(agentPrefix) }

    public static func withoutAgentCredentials(_ env: [String: String]) -> [String: String] {
        env.filter { !isAgentCredential($0.key) }
    }

    /// This process's own environment without them, so nothing it starts inherits one. Kore and
    /// kore-host's daemon, at launch (after Kore's trampoline, which becomes a chat's CLI).
    public static func dropInheritedAgentCredentials() {
        for name in ProcessInfo.processInfo.environment.keys where isAgentCredential(name) { unsetenv(name) }
    }

    /// install.sh's and build-app.sh's own settings: the `open` that starts Kore after an install
    /// or an update passes them on, and Kore reads none of them.
    public static let installVariables: Set<String> = [
        "KORE_BUILD_SHA", "KORE_SOURCE_COMMIT", "KORE_RELEASE_TAG", "KORE_SIGN_IDENTITY", "KORE_RELEASES",
        "KORE_RELEASE_KEY", "KORE_REPO", "KORE_DIR", "KORE_APP", "KORE_FORCE", "KORE_NO_BUILD", "KORE_NO_OPEN",
    ]

    /// A dev run has a `KORE_` hook in its environment. The agent channel's variables aren't
    /// hooks: every chat's shell has them, so a Kore started from one is still the owner's. Nor
    /// are the installer's: a Kore it started saves its windows as any other.
    public static func isDevRun(_ environment: [String: String]) -> Bool {
        environment.keys.contains { $0.hasPrefix("KORE_") && !forwarded.contains($0) && $0 != chatVariable && !installVariables.contains($0) }
    }

    /// `codex app-server`'s: config overrides for this process only.
    public static func codexArguments(_ server: Server = mac) -> [String] {
        guard let command = server.command, let path = tomlString(command.path),
            let args = try? JSONSerialization.data(withJSONObject: server.arguments, options: [.withoutEscapingSlashes])
        else { return [] }
        let names = (forwarded + server.variables.keys.filter { !forwarded.contains($0) }.sorted()).compactMap(tomlString).joined(separator: ",")
        return [
            "-c", "mcp_servers.\(Self.server).command=\(path)",
            "-c", "mcp_servers.\(Self.server).args=\(String(decoding: args, as: UTF8.self))",
            "-c", "mcp_servers.\(Self.server).env_vars=[\(names)]",
            // kore_wait holds a call up to 300 s; a box's kore-host waits 335 s for the Mac.
            "-c", "mcp_servers.\(Self.server).tool_timeout_sec=345",
        ] + (server.approved ? ["-c", #"mcp_servers.\#(Self.server).default_tools_approval_mode="approve""#] : [])
    }

    /// A TOML basic string: JSON's escapes are TOML's.
    static func tomlString(_ text: String) -> String? {
        (try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes]))
            .map { String(String(decoding: $0, as: UTF8.self).dropFirst().dropLast()) }
    }

    /// Told to every chat's agent at launch (claude's appended system prompt, codex's developer
    /// instructions).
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

    /// Joined with any instructions the chat already has (an imported chat's).
    public static func instructions(with other: String?, _ server: Server = mac) -> String {
        guard let other, !other.isEmpty else { return server.instructions }
        return other + "\n\n" + server.instructions
    }

    /// The line the next turn carries after Arsenal changed for the chat: the tier's name and the chat's short id.
    public static func note(tier: String?, chat short: String) -> String {
        guard let tier else { return "\(notePrefix) Arsenal is now off for this chat (\(short)): the kore tools won't act until the user turns it on." }
        return "\(notePrefix) Arsenal is now \(tier) for this chat (\(short)): the kore tools act within that tier."
    }

    public static let notePrefix = "Kore note:"

    /// A note Kore put before the user's words (Claude: a text block of its own).
    public static func isNote(_ text: String) -> Bool { text.hasPrefix(notePrefix) }

    /// The CLI's environment: Kore's resolved one, the chat's variables over it, and `pathFirst`
    /// at the front of PATH.
    public static func environment(_ resolved: [String: String], _ extra: [String: String], pathFirst: String?) -> [String: String] {
        var environment = resolved.merging(extra) { $1 }
        if let pathFirst {
            let rest = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0 != pathFirst }
            environment["PATH"] = ([pathFirst] + rest).joined(separator: ":")
        }
        return environment
    }
}
