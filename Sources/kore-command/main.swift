import AgentTools
import Darwin
import Foundation
import KoreNet

let usage = """
    usage: kore                  open Kore
           kore <folder>         open a folder in Kore (kore . for this one)
           kore setup [claude|codex] [--verbose]
                                 install the agent CLIs that are missing
           kore update           update Kore to the latest version
           \(Reads.usage)
           kore logs [--since 10m] [--chat X] [--turn T] [--level warn] [-f] [--json] [log…]
                                 Kore's own logs, read from their files (Kore needn't run);
                                 the last hour unless --since says (--all: everything)
           kore send --as <service> <chat id> "message" [--now] [--folder F]
                                 a service's message (kore allow <service> --service)
           \(ServiceCommands.usage("kore").replacingOccurrences(of: "\n", with: "\n           "))
           kore mcp              the same reads as an MCP server, on stdio
           kore help             show this

    \(Reads.notes)
    A folder named like a command opens with a slash: kore ./ls
    """

let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case "help", "-h", "--help":
    print(usage)
case "logs":
    exit(Logs.run(Array(arguments.dropFirst())))
case "hook" where arguments.dropFirst().first == "pretool":
    exit(KoreAskList.runHook(Array(arguments.dropFirst(2))))
case "mcp":
    exit(MCPServer.run())
case "allow" where arguments.contains("--service"):
    exit(ServiceCommands.allow(Array(arguments.dropFirst()), inChat: AgentClient.inChat, sendWith: "kore", ask: AgentClient.allowService))
case "revoke" where arguments.count == 2:
    exit(ServiceCommands.revoke(arguments[1], AgentClient.services, inChat: AgentClient.inChat))
case "grants":
    for line in ServiceCommands.lines(AgentClient.services) { print(line) }
case "send" where arguments.contains("--as"):
    guard let at = arguments.firstIndex(of: "--as"), at + 1 < arguments.count else { exit(Reads.fail("--as names the service", code: 2)) }
    let name = arguments[at + 1]
    var rest = Array(arguments.dropFirst())
    rest.removeSubrange((at - 1)...at)
    exit(Reads.run("send", rest, unreachable: AgentClient.serviceUnreachableLine) { () throws(AgentFailure) in try AgentClient(service: name) })
case "pipe":
    exit(PipeClient.run(Array(arguments.dropFirst())))
case let first? where Reads.names.contains(first):
    exit(Reads.run(first, Array(arguments.dropFirst()), unreachable: MCPServer.unreachableLine) { () throws(AgentFailure) in try AgentClient() })
default:
    openWithScript(arguments)
}

func openWithScript(_ arguments: [String]) -> Never {
    let script: String
    if let path = ProcessInfo.processInfo.environment["KORE_SCRIPT"], !path.isEmpty {
        script = path
    } else {
        var size = UInt32(MAXPATHLEN)
        var raw = [CChar](repeating: 0, count: Int(size))
        _ = _NSGetExecutablePath(&raw, &size)
        let me = URL(fileURLWithPath: String(decoding: raw.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)).resolvingSymlinksInPath()
        script = me.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/kore.zsh").path
    }
    guard FileManager.default.isReadableFile(atPath: script) else {
        FileHandle.standardError.write(Data("kore: can't find the Kore app this came with\n".utf8))
        exit(1)
    }
    let argv = ["/bin/zsh", script] + arguments
    var cArgs = argv.map { strdup($0) } + [nil]
    execv("/bin/zsh", &cArgs)
    FileHandle.standardError.write(Data("kore: couldn't run zsh\n".utf8))
    exit(1)
}
