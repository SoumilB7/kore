import AgentTools
import AppKit
import Foundation
import KoreCore
import KoreTrust
@testable import LinkProtocol
@testable import src
import Testing

@testable import HostClient
@testable import KoreLink
@testable import KoreUI

/// A service on the Mac (the owner, 2026-12-05: "add services which can use that command
/// anywhere"; 2026-12-06: only the owner's Allow makes one): `kore allow <name> --service` shows
/// the Allow card and Kore keeps the pass with this Mac's signature; the program says hello on
/// Kore's agent socket with that pass and sends messages, nothing else (`kore send --as <name>`).
/// Refused without an approval Kore can check, once revoked, from a chat's own process, while
/// Arsenal is off, or to a chat its `--to` doesn't name exactly; a closed chat opens from
/// `--folder`'s History, 2 a minute.
extension AgentChannelTests {
    @MainActor
    @Suite("a service's sends on the Mac", .serialized)
    struct ServiceSendTests {
        typealias Rig = SendWakeTests.Rig

        /// This Mac's identity in the test, and its cards, answered as `allow` says.
        static let me = (device: UUID(), signer: SoftwareIdentity())
        final class Cards {
            var shown: [DeviceCardInfo] = []
            var allow = true
        }

        /// The rig, its test process outside every chat (the rig's caller CLI is this test's parent).
        func rig(_ past: [SessionSummary] = [], cli: String = "claude", outside: Bool = true) async throws -> (Rig, Cards) {
            let rig = try Rig(past, callerCLI: cli)
            if outside { AgentPasses.shared.ended(getppid()) }
            try? FileManager.default.removeItem(at: AgentChannel.serviceGrants.folder)
            AgentChannel.serviceLimits = ServiceLimits()
            AgentChannel.serviceIdentity = { (Self.me.device, Self.me.signer) }
            let cards = Cards()
            let asks = DeviceAsks()
            asks.present = { info, answer in
                cards.shown.append(info)
                answer(cards.allow)
            }
            asks.dismiss = {}
            AgentChannel.serviceAsks = { asks }
            AgentChannel.installServiceCards()
            _ = await AgentChannel.serviceReady()
            return (rig, cards)
        }

        func finish(_ rig: Rig) {
            try? FileManager.default.removeItem(at: AgentChannel.serviceGrants.folder)
            rig.finish()
        }

        /// A service as the owner's Allow makes it, signed by `signer`.
        @discardableResult
        func grant(_ name: String, to: String? = nil, from: String? = nil, signer: (any IdentitySigner)? = nil, machine: UUID? = nil) throws -> String {
            var made = ServicePasses.asked(ServiceRequest(name: name, to: to, from: from), to: to, machine: machine ?? Self.me.device, now: Date())
            made.approval.by = Self.me.device
            let signature = try (signer ?? Self.me.signer).sign(made.approval.digest)
            try AgentChannel.serviceGrants.save(ServiceGrant(made.approval, pass: made.pass, toTitle: nil, signature: signature))
            return made.pass
        }

        /// A hello as `name` with `pass`, then each command: the welcome (or bye), and the answers.
        func call(_ rig: Rig, _ name: String, _ pass: String, _ commands: [(String, [String: Any])]) async -> [AgentLine?] {
            await say(rig, ["type": "hello", "proto": 1, "client": "kore", "service": name, "pass": pass], commands)
        }

        func say(_ rig: Rig, _ hello: [String: Any], _ commands: [(String, [String: Any])] = []) async -> [AgentLine?] {
            let path = rig.socket
            let first = UncheckedArgs(hello)
            let sent = commands.map { (cmd: $0.0, args: UncheckedArgs($0.1)) }
            return await off {
                guard let client = AgentTestClient(path: path) else { return [nil] }
                defer { client.close() }
                client.send(first.args)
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
            let (rig, _) = try await rig(cli: cli)
            defer { finish(rig) }
            let pass = try grant("watcher")
            let lines = await call(rig, "watcher", pass, [sendTo(AgentReads.short(rig.caller.id.uuidString), "Build failed on main")])
            #expect(lines[0]?["type"] as? String == "welcome" && lines[0]?["commands"] as? [String] == ["chat.send"], "\(String(describing: lines[0]?.object))")
            #expect((lines[0]?["caller"] as? [String: Any])?["class"] as? String == "service")
            #expect(lines[1]?["ok"] as? Bool == true, "\(String(describing: lines[1]?.object))")
            let said = MessageSender.serviceText("watcher", "Build failed on main")
            #expect(await reached(said))
            #expect(rig.caller.transcriptView.entries.contains { $0.kind == .user && $0.text == said && $0.sender?.isService == true && $0.sender?.name == "watcher" })
        }

        /// `kore allow --service`: the card, and only Allow keeps a pass, signed by this Mac; Deny
        /// keeps nothing; again, the card says it replaces it.
        @Test func allowShowsTheCardAndSigns() async throws {
            let (rig, cards) = try await rig()
            defer { finish(rig) }
            func allow(_ name: String, _ extra: [String: Any] = [:]) async -> AgentLine? {
                var asked: [String: Any] = ["name": name]
                asked.merge(extra) { $1 }
                return await say(rig, ["type": "hello", "proto": 1, "client": "kore", "allow": asked])[0]
            }
            cards.allow = false
            let denied = await allow("watcher")
            #expect(denied?["type"] as? String == "bye" && denied?["message"] as? String == "Not allowed on this Mac.")
            #expect(AgentChannel.serviceGrants.load("watcher") == nil && cards.shown.count == 1)
            cards.allow = true
            let allowed = await allow("watcher")
            #expect(allowed?["type"] as? String == "allowed", "\(String(describing: allowed?.object))")
            #expect((allowed?["message"] as? String)?.hasPrefix("allowed service watcher on this Mac: sends to any chat") == true)
            let grant = try #require(AgentChannel.serviceGrants.load("watcher"))
            #expect(ServicePasses.unapproved(grant, machine: Self.me.device, key: AgentChannel.serviceKey) == nil)
            #expect(cards.shown.last?.title == "Allow service watcher?" && cards.shown.last?.facts?.first?.value == "Any chat")
            let again = await allow("watcher")
            #expect(again?["type"] as? String == "allowed" && cards.shown.last?.facts?.contains { $0.name == "Replaces" } == true)
            #expect(AgentChannel.serviceGrants.load("watcher")?.passHash != grant.passHash)
            // From a chat's own process: refused before any card.
            AgentPasses.shared.register(rig.caller.agentPass, pid: getppid())
            let shown = cards.shown.count
            let inChat = await allow("other")
            #expect(inChat?["type"] as? String == "bye" && inChat?["message"] as? String == ServiceCommands.inChatLine)
            #expect(cards.shown.count == shown)
            // `--from` a program that isn't there.
            AgentPasses.shared.ended(getppid())
            let missing = await allow("x", ["from": "/nonexistent/watch"])
            #expect((missing?["message"] as? String)?.hasPrefix("No program at") == true)
        }

        /// A file Kore didn't sign (or signed for another machine) sends nothing.
        @Test func onlyTheOwnersApprovalSends() async throws {
            let (rig, _) = try await rig()
            defer { finish(rig) }
            let forged = try grant("forged", signer: SoftwareIdentity())
            let elsewhere = try grant("elsewhere", machine: UUID())
            for (name, pass) in [("forged", forged), ("elsewhere", elsewhere)] {
                let lines = await call(rig, name, pass, [])
                #expect(lines[0]?["type"] as? String == "bye" && lines[0]?["message"] as? String == AgentChannel.serviceDeniedLine, "\(name)")
            }
            let rows = ArsenalServices.list()
            #expect(rows.first { $0.name == "forged" }?.allowed == false)
        }

        @Test func refusedWithoutItsPassFromAChatOrOnceRevoked() async throws {
            let (rig, _) = try await rig()
            defer { finish(rig) }
            let id = AgentReads.short(rig.caller.id.uuidString)
            let none = await call(rig, "stranger", "x", [])
            #expect(none[0]?["type"] as? String == "bye" && none[0]?["message"] as? String == AgentChannel.serviceDeniedLine)
            let pass = try grant("watcher")
            let wrong = await call(rig, "watcher", String(repeating: "0", count: 64), [])
            #expect(wrong[0]?["type"] as? String == "bye")
            // Only a send: anything else is refused, the connection kept.
            let other = await call(rig, "watcher", pass, [("chat.show", ["chat": id]), sendTo(id, "still here", when: "queue")])
            #expect(other[1]?["ok"] as? Bool == false && other[1]?["message"] as? String == AgentChannel.serviceOnlyLine)
            #expect(other[2]?["ok"] as? Bool == true, "\(String(describing: other[2]?.object))")
            // Another sender's message can't wear a service's lead.
            #expect(MessageSender.serviceLed("From service watcher: x"))
            // Revoked: refused at its hello.
            #expect(AgentChannel.serviceGrants.revoke("watcher"))
            let revoked = await call(rig, "watcher", pass, [])
            #expect(revoked[0]?["type"] as? String == "bye" && revoked[0]?["code"] as? String == "denied")
        }

        @Test func aChatsOwnProcessIsRefused() async throws {
            let (rig, _) = try await rig(outside: false)
            defer { finish(rig) }
            let pass = try grant("watcher")
            let lines = await call(rig, "watcher", pass, [])
            #expect(lines[0]?["type"] as? String == "bye" && lines[0]?["message"] as? String == AgentChannel.serviceChatLine)
        }

        /// Arsenal's switch off: the socket stays while a service has a pass, and says so plainly;
        /// nothing else is let in.
        @Test func arsenalOffSaysSo() async throws {
            let (rig, _) = try await rig()
            defer {
                AgentGrants.setEnabled(true)
                finish(rig)
            }
            let pass = try grant("watcher")
            AgentGrants.setEnabled(false)
            #expect(AgentGrants.wanted)
            let lines = await call(rig, "watcher", pass, [])
            #expect(lines[0]?["type"] as? String == "bye" && lines[0]?["message"] as? String == AgentChannel.serviceOffLine, "\(String(describing: lines[0]?.object))")
            let chat = await say(rig, ["type": "hello", "proto": 1, "client": "kore"])
            #expect(chat[0]?["type"] as? String == "bye")
        }

        /// `--to` is the chat's CLI session id, resolved at `allow` and matched exactly; a title
        /// names no chat.
        @Test func toNarrowsExactlyAndATitleNamesNone() async throws {
            let (rig, _) = try await rig([SendWakeTests.login])
            defer { finish(rig) }
            let id = rig.caller.id.uuidString
            let elsewhere = try grant("one", to: "0123abcd")
            let refused = await call(rig, "one", elsewhere, [sendTo(AgentReads.short(id), "x", when: "queue")])
            #expect(refused[1]?["ok"] as? Bool == false && (refused[1]?["message"] as? String)?.hasPrefix("This service sends only to") == true)
            // A prefix of the chat's session isn't the chat.
            let short = String(SendWakeTests.login.id.prefix(8))
            let prefixed = try grant("prefix", to: short)
            let folder = rig.home.folder.path
            let open = await call(rig, "prefix", prefixed, [sendTo(short, "x", folder: folder)])
            #expect(open[1]?["ok"] as? Bool == false, "\(String(describing: open[1]?.object))")
            let exact = try grant("two", to: SendWakeTests.login.id)
            let sent = await call(rig, "two", exact, [sendTo(short, "x", folder: folder), sendTo(rig.caller.title, "x", when: "queue")])
            #expect(sent[1]?["ok"] as? Bool == true, "\(String(describing: sent[1]?.object))")
            #expect(sent[2]?["ok"] as? Bool == false && (sent[2]?["message"] as? String)?.contains("never a title") == true, "\(String(describing: sent[2]?.object))")
        }

        /// A chat that isn't open: from `--folder`'s History, opened as History opens it, then sent.
        @Test func aClosedChatOpensFromItsFoldersHistory() async throws {
            let (rig, _) = try await rig([SendWakeTests.login])
            defer { finish(rig) }
            let pass = try grant("watcher")
            let short = AgentRefs.short(SendWakeTests.login.id)
            let lines = await call(rig, "watcher", pass, [sendTo(short, "deploy is red"), sendTo(short, "again", folder: rig.home.folder.path)])
            #expect(lines[1]?["ok"] as? Bool == false && (lines[1]?["message"] as? String)?.contains("--folder") == true, "\(String(describing: lines[1]?.object))")
            #expect(lines[2]?["ok"] as? Bool == true, "\(String(describing: lines[2]?.object))")
            #expect(rig.home.tabs.contains { $0.chat?.sessionId == SendWakeTests.login.id || $0.chat?.listedId == SendWakeTests.login.id })
            #expect(await reached(MessageSender.serviceText("watcher", "again")))
        }

        /// Every attempt counts: 10 a minute a service, 30 for this Mac; a wrong pass counts too.
        @Test func aMinutesRate() async throws {
            let (rig, _) = try await rig()
            defer { finish(rig) }
            let id = AgentReads.short(rig.caller.id.uuidString)
            let pass = try grant("chatty")
            // Its hello is one; its sends the rest.
            let lines = await call(rig, "chatty", pass, (0..<ServiceLimits.perMinute).map { sendTo(id, "m\($0)", when: "queue") })
            #expect(lines.dropFirst().prefix(ServiceLimits.perMinute - 1).allSatisfy { $0?["ok"] as? Bool == true })
            #expect(lines.last??["code"] as? String == "limit")
            let quiet = try grant("quiet")
            let other = await call(rig, "quiet", quiet, [sendTo(id, "mine", when: "queue")])
            #expect(other[1]?["ok"] as? Bool == true)
        }

        /// The Services row in Arsenal's popup: each service, "new" once, and Revoke.
        @Test func theServicesRow() async throws {
            let (rig, _) = try await rig()
            defer { finish(rig) }
            ArsenalServices.defaults = UserDefaults(suiteName: "kore-services-\(UUID().uuidString.prefix(6))")!
            defer { ArsenalServices.defaults = .standard }
            #expect(ArsenalServices.items().isEmpty)
            try grant("watcher")
            let first = ArsenalServices.items()
            #expect(first.last?.title == "Services" && first.last?.key == "1 new")
            #expect(first.last?.children.first?.key == "new")
            let second = ArsenalServices.items()
            #expect(second.last?.key == "1" && second.last?.children.first?.key == nil)
            second.last?.children.first?.children.last?.action?()
            #expect(AgentChannel.serviceGrants.load("watcher") == nil)
        }

        /// Its file: 0600, in a 0700 folder beside the socket.
        @Test func itsFile() async throws {
            let (rig, _) = try await rig()
            defer { finish(rig) }
            try grant("watcher")
            let services = AgentChannel.serviceGrants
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
