import AgentTools
import AppKit
import Foundation
import KoreCore
@testable import LinkProtocol
@testable import src
import Testing

@testable import KoreLink
@testable import KoreUI

/// A service on the Mac (the owner, 2026-12-05: "add services which can use that command
/// anywhere"): a program that isn't a chat says hello on Kore's agent socket with its own pass
/// (`kore allow <name> --service`, a 0600 file beside the socket) and sends messages, nothing
/// else (`kore send --as <name>`). Refused without its grant, once revoked, from a chat's own
/// process, or to a chat its `--to` doesn't name; a closed chat opens from `--folder`'s History.
extension AgentChannelTests {
    @MainActor
    @Suite("a service's sends on the Mac", .serialized)
    struct ServiceSendTests {
        typealias Rig = SendWakeTests.Rig

        /// The rig, its test process outside every chat (the rig's caller CLI is this test's parent).
        func rig(_ past: [SessionSummary] = [], cli: String = "claude", outside: Bool = true) throws -> Rig {
            let rig = try Rig(past, callerCLI: cli)
            if outside { AgentPasses.shared.ended(getppid()) }
            try? FileManager.default.removeItem(at: AgentChannel.serviceGrants.folder)
            return rig
        }

        /// A hello as `name` with `pass`, then each command: the welcome (or bye), and the answers.
        func call(_ rig: Rig, _ name: String, _ pass: String, _ commands: [(String, [String: Any])]) async -> [AgentLine?] {
            let path = rig.socket
            let sent = commands.map { (cmd: $0.0, args: UncheckedArgs($0.1)) }
            return await off {
                guard let client = AgentTestClient(path: path) else { return [nil] }
                defer { client.close() }
                client.send(["type": "hello", "proto": 1, "client": "kore", "service": name, "pass": pass])
                var lines = [client.next()]
                for (n, command) in sent.enumerated() { lines.append(client.command("s\(n)", command.cmd, command.args.args)) }
                return lines
            }
        }

        func sendTo(_ chat: String, _ text: String, when: String = "now", folder: String? = nil) -> (String, [String: Any]) {
            var args: [String: Any] = ["chat": chat, "text": text, "when": when]
            if let folder { args["folder"] = folder }
            return ("chat.send", args)
        }

        func reached(_ text: String) async -> Bool {
            for _ in 0..<5000 where !WakeBackend.made.contains(where: { $0.sent.contains(text) }) { await Task.yield() }
            return WakeBackend.made.contains { $0.sent.contains(text) }
        }

        @Test(arguments: ["claude", "codex"])
        func aServiceSendsWithItsTag(_ cli: String) async throws {
            let rig = try rig(cli: cli)
            defer { rig.finish() }
            let grant = try AgentChannel.serviceGrants.allow("watcher", to: nil)
            let lines = await call(rig, "watcher", grant.secret, [sendTo(AgentReads.short(rig.caller.id.uuidString), "Build failed on main")])
            #expect(lines[0]?["type"] as? String == "welcome" && lines[0]?["commands"] as? [String] == ["chat.send"], "\(String(describing: lines[0]?.object))")
            #expect((lines[0]?["caller"] as? [String: Any])?["class"] as? String == "service")
            #expect(lines[1]?["ok"] as? Bool == true, "\(String(describing: lines[1]?.object))")
            let said = MessageSender.serviceText("watcher", "Build failed on main")
            #expect(await reached(said))
            #expect(rig.caller.transcriptView.entries.contains { $0.kind == .user && $0.text == said && $0.sender?.isService == true && $0.sender?.name == "watcher" })
        }

        @Test func refusedWithoutItsGrantFromAChatOrOnceRevoked() async throws {
            let rig = try rig()
            defer { rig.finish() }
            let id = AgentReads.short(rig.caller.id.uuidString)
            let none = await call(rig, "stranger", "x", [])
            #expect(none[0]?["type"] as? String == "bye" && none[0]?["message"] as? String == AgentChannel.serviceDeniedLine)
            let grant = try AgentChannel.serviceGrants.allow("watcher", to: nil)
            let wrong = await call(rig, "watcher", String(repeating: "0", count: 64), [])
            #expect(wrong[0]?["type"] as? String == "bye")
            // Only a send: anything else is refused, the connection kept.
            let other = await call(rig, "watcher", grant.secret, [("chat.show", ["chat": id]), sendTo(id, "still here", when: "queue")])
            #expect(other[1]?["ok"] as? Bool == false && other[1]?["message"] as? String == AgentChannel.serviceOnlyLine)
            #expect(other[2]?["ok"] as? Bool == true, "\(String(describing: other[2]?.object))")
            // Revoked: refused at its next command, and its connection ends.
            #expect(AgentChannel.serviceGrants.revoke("watcher"))
            let revoked = await call(rig, "watcher", grant.secret, [])
            #expect(revoked[0]?["type"] as? String == "bye" && revoked[0]?["code"] as? String == "denied")
        }

        @Test func aChatsOwnProcessIsRefused() async throws {
            let rig = try rig(outside: false)
            defer { rig.finish() }
            let grant = try AgentChannel.serviceGrants.allow("watcher", to: nil)
            let lines = await call(rig, "watcher", grant.secret, [])
            #expect(lines[0]?["type"] as? String == "bye" && lines[0]?["message"] as? String == AgentChannel.serviceChatLine)
        }

        @Test func toNarrowsAndATitleNamesNone() async throws {
            let rig = try rig()
            defer { rig.finish() }
            let id = rig.caller.id.uuidString
            let elsewhere = try AgentChannel.serviceGrants.allow("one", to: "0123abcd")
            let refused = await call(rig, "one", elsewhere.secret, [sendTo(AgentReads.short(id), "x", when: "queue")])
            #expect(refused[1]?["ok"] as? Bool == false && (refused[1]?["message"] as? String)?.hasPrefix("This service sends only to") == true)
            let mine = try AgentChannel.serviceGrants.allow("two", to: String(id.prefix(8)))
            let sent = await call(rig, "two", mine.secret, [sendTo(AgentReads.short(id), "x", when: "queue"), sendTo(rig.caller.title, "x", when: "queue")])
            #expect(sent[1]?["ok"] as? Bool == true, "\(String(describing: sent[1]?.object))")
            #expect(sent[2]?["ok"] as? Bool == false && (sent[2]?["message"] as? String)?.contains("never a title") == true, "\(String(describing: sent[2]?.object))")
        }

        /// A chat that isn't open: from `--folder`'s History, opened as History opens it, then sent.
        @Test func aClosedChatOpensFromItsFoldersHistory() async throws {
            let rig = try rig([SendWakeTests.login])
            defer { rig.finish() }
            let grant = try AgentChannel.serviceGrants.allow("watcher", to: nil)
            let short = AgentRefs.short(SendWakeTests.login.id)
            let lines = await call(rig, "watcher", grant.secret, [sendTo(short, "deploy is red"), sendTo(short, "again", folder: rig.home.folder.path)])
            #expect(lines[1]?["ok"] as? Bool == false && (lines[1]?["message"] as? String)?.contains("--folder") == true, "\(String(describing: lines[1]?.object))")
            #expect(lines[2]?["ok"] as? Bool == true, "\(String(describing: lines[2]?.object))")
            #expect(rig.home.tabs.contains { $0.chat?.sessionId == SendWakeTests.login.id || $0.chat?.listedId == SendWakeTests.login.id })
            #expect(await reached(MessageSender.serviceText("watcher", "again")))
        }

        /// 10 a minute, as a chat's sends; another service has its own.
        @Test func aMinutesRate() async throws {
            let rig = try rig()
            defer { rig.finish() }
            let id = AgentReads.short(rig.caller.id.uuidString)
            let grant = try AgentChannel.serviceGrants.allow("chatty", to: nil)
            let lines = await call(rig, "chatty", grant.secret, (0...AgentChannel.sendsPerMinute).map { sendTo(id, "m\($0)", when: "queue") })
            #expect(lines.dropFirst().prefix(AgentChannel.sendsPerMinute).allSatisfy { $0?["ok"] as? Bool == true })
            #expect(lines.last??["code"] as? String == "limit")
            let quiet = try AgentChannel.serviceGrants.allow("quiet", to: nil)
            let other = await call(rig, "quiet", quiet.secret, [sendTo(id, "mine", when: "queue")])
            #expect(other[1]?["ok"] as? Bool == true)
        }

        /// `kore allow --service`'s file: 0600, in a 0700 folder beside the socket.
        @Test func itsFile() throws {
            let rig = try rig()
            defer { rig.finish() }
            let services = AgentChannel.serviceGrants
            #expect(ServiceCommands.allow(["watcher", "--service"], services, inChat: false, sendWith: "kore") == 0)
            let mode = { (path: String) in ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? NSNumber)?.intValue }
            #expect(mode(services.folder.appendingPathComponent("watcher.json").path) == 0o600 && mode(services.folder.path) == 0o700)
            #expect(services.folder.deletingLastPathComponent().path == AgentChannel.directory.path)
            #expect(ServiceCommands.lines(services) == ["watcher\tservice\tany chat"])
        }
    }
}

/// Arguments carried into the client's thread.
struct UncheckedArgs: @unchecked Sendable {
    let args: [String: Any]
    init(_ args: [String: Any]) { self.args = args }
}
