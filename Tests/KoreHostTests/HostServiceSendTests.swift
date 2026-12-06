import AgentTools
import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// A service on a box (the owner, 2026-12-05: "add services which can use that command
/// anywhere"): a program that isn't a chat sends messages into the box's chats with a pass of its
/// own (`kore-host allow <name> --service`, `kore-host kore send --as <name>`), answered by the box
/// itself on `agent.sock`. It sends and nothing else; refused without its grant, once revoked,
/// from a chat's own process, past its rate, or to a chat its `--to` doesn't name.
extension HostArsenalTests {
    @Suite("kore-host, a service's sends", .serialized)
    @MainActor
    struct HostServiceSendTests {
        /// A virtual clock for the rate.
        final class Clock { var now = Date(timeIntervalSince1970: 1_800_000_000) }

        func rig(_ provider: String = "claude") throws -> (HostRig, HostChat, HostArsenalTests.Made, Clock) {
            let made = HostArsenalTests.Made()
            let (rig, _, _) = try HostArsenalTests().rig(made)
            let clock = Clock()
            rig.host.now = { clock.now }
            let target = try #require(rig.host.newChat(folder: rig.folder.path, provider: provider, modelId: nil))
            return (rig, target, made, clock)
        }

        func store(_ rig: HostRig) -> ServiceGrantStore { ServiceGrantStore(grants: rig.paths.grants) }

        func send(_ rig: HostRig, _ grant: ServiceGrant?, _ chat: String, _ text: String = "Build failed on main", when: String? = "now", name: String? = nil, pass: String? = nil) -> BoxToolResult {
            rig.host.serviceSent(
                BoxServiceSend(service: name ?? grant?.name ?? "", pass: pass ?? grant?.secret ?? "", chat: chat, text: text, when: when), peer: getpid())
        }

        /// The chat's rows have the message as the service's: its lead for the CLI, its tag for the view.
        func tagged(_ hc: HostChat, _ service: String, _ text: String) -> Bool {
            (hc.chat?.transcriptView.entries ?? []).contains {
                $0.kind == .user && $0.text == MessageSender.serviceText(service, text) && $0.sender?.isService == true && $0.sender?.name == service
            }
        }

        @Test(arguments: ["claude", "codex"])
        func aServiceSendsIntoAChatWithItsTag(_ provider: String) async throws {
            let (rig, target, _, _) = try rig(provider)
            defer { rig.finish() }
            let grant = try store(rig).allow("watcher", to: nil)
            let sent = send(rig, grant, AgentRefs.short(target.id))
            #expect(sent.ok, "\(sent.text)")
            try await until { tagged(target, "watcher", "Build failed on main") }
            // The view shows the text alone, the tag saying who sent it; the CLI reads the lead.
            #expect(MessageSender.shownText(MessageSender.serviceText("watcher", "hi"), sender: .service("watcher")) == "hi")
            #expect(MessageSender.service(in: MessageSender.serviceText("watcher", "hi"))?.name == "watcher")
            #expect(MessageSender.service("watcher").place(seenFrom: "devbox") == .same)
            // Queued by default, as a chat's send.
            let queued = send(rig, grant, target.id, "later", when: nil)
            #expect(queued.ok && queued.text.contains(Chat.heldLine), "\(queued.text)")
        }

        /// Through the socket, as `kore-host kore send --as` sends it.
        @Test func overTheAgentSocket() async throws {
            let (rig, target, _, _) = try rig()
            defer { rig.finish() }
            let grant = try store(rig).allow("cron", to: nil)
            let frame = BoxTools.encode(BoxServiceSend(service: "cron", pass: grant.secret, chat: target.id, text: "nightly done", when: "now"))
            let socket = rig.paths.agentSocket.path
            let data = await Task.detached { HostToolServer.exchange(frame, at: socket, wait: 10) }.value
            let result = try JSONDecoder().decode(BoxToolResult.self, from: try #require(data))
            #expect(result.ok, "\(result.text)")
            try await until { tagged(target, "cron", "nightly done") }
        }

        /// No grant, a wrong pass, a revoked grant: one refusal, nothing sent.
        @Test func refusedWithoutItsGrantAndOnceRevoked() async throws {
            let (rig, target, _, _) = try rig()
            defer { rig.finish() }
            let id = AgentRefs.short(target.id)
            let none = send(rig, nil, id, name: "stranger", pass: "x")
            #expect(!none.ok && none.code == "denied" && none.text == HostDaemon.serviceDeniedLine)
            let grant = try store(rig).allow("watcher", to: nil)
            let wrong = send(rig, grant, id, pass: String(repeating: "0", count: 64))
            #expect(!wrong.ok && wrong.text == HostDaemon.serviceDeniedLine)
            #expect(send(rig, grant, id).ok)
            #expect(store(rig).revoke("watcher"))
            let revoked = send(rig, grant, id, "after")
            #expect(!revoked.ok && revoked.code == "denied" && revoked.text == HostDaemon.serviceDeniedLine)
            // Made again: a new pass, the old one refused.
            let again = try store(rig).allow("watcher", to: nil)
            #expect(!send(rig, grant, id).ok && send(rig, again, id).ok)
            #expect(!tagged(target, "watcher", "after"))
        }

        /// A process under a chat's CLI uses that chat's tools, never a service's pass.
        @Test func aChatsOwnProcessIsRefused() throws {
            let (rig, target, _, _) = try rig()
            defer { rig.finish() }
            let grant = try store(rig).allow("watcher", to: nil)
            let me = getpid()
            GuardRoots.shared.register(me, start: GuardHere.process(me)?.start, owner: .chat(target.id))
            defer { GuardRoots.shared.ended(me) }
            let refused = send(rig, grant, target.id)
            #expect(!refused.ok && refused.text == HostDaemon.serviceChatLine)
        }

        /// `--to` keeps it to one chat; a title never names one.
        @Test func toNarrowsAndATitleNamesNone() throws {
            let (rig, target, _, _) = try rig()
            defer { rig.finish() }
            let other = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil))
            let grant = try store(rig).allow("one", to: AgentRefs.short(target.id))
            #expect(send(rig, grant, target.id).ok)
            let elsewhere = send(rig, grant, other.id)
            #expect(!elsewhere.ok && elsewhere.text.hasPrefix("This service sends only to"), "\(elsewhere.text)")
            other.setTitle("Deploys")
            let titled = send(rig, try store(rig).allow("any", to: nil), "Deploys")
            #expect(!titled.ok && titled.text.contains("never a title"), "\(titled.text)")
            #expect(throws: ServiceGrantError.self) { try store(rig).allow("bad", to: "Deploys") }
        }

        /// 10 a minute per service, on the daemon's clock; another service has its own.
        @Test func aMinutesRate() throws {
            let (rig, target, _, clock) = try rig()
            defer { rig.finish() }
            let grant = try store(rig).allow("chatty", to: nil)
            for n in 0..<HostDaemon.serviceSendsPerMinute { #expect(send(rig, grant, target.id, "m\(n)", when: nil).ok, "\(n)") }
            let over = send(rig, grant, target.id, "over", when: nil)
            #expect(!over.ok && over.code == "limit" && over.text.hasPrefix("10 messages a minute at most"), "\(over.text)")
            #expect(send(rig, try store(rig).allow("quiet", to: nil), target.id, "mine", when: nil).ok)
            clock.now += 61
            #expect(send(rig, grant, target.id, "next minute", when: nil).ok)
        }

        /// A closed chat opens again for it; an archived one doesn't.
        @Test func aClosedChatOpensAndAnArchivedOneDoesnt() async throws {
            let (rig, target, _, _) = try rig()
            defer { rig.finish() }
            let grant = try store(rig).allow("watcher", to: nil)
            rig.host.close(target)
            #expect(!rig.host.chats.contains { $0 === target })
            let sent = send(rig, grant, target.id, "wake up")
            #expect(sent.ok, "\(sent.text)")
            #expect(rig.host.chats.contains { $0 === target })
            try await until { tagged(target, "watcher", "wake up") }
            rig.host.close(target)
            target.setArchived(true)
            let archived = send(rig, grant, target.id, "again")
            #expect(!archived.ok && archived.code == "no_chat", "\(archived.text)")
        }

        /// Its pass is a 0600 file in a 0700 folder apart from the link's grants, which never list
        /// or load it; `grants` lists it, `revoke` ends it, and a chat's shell can't make one.
        @Test func itsFileAndItsCommands() throws {
            let (rig, _, _, _) = try rig()
            defer { rig.finish() }
            let services = store(rig)
            #expect(ServiceCommands.allow(["watcher", "--service", "--to", "0123abcd"], services, inChat: false, sendWith: "kore-host kore") == 0)
            let file = services.folder.appendingPathComponent("watcher.json").path
            let mode = { (path: String) in ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? NSNumber)?.intValue }
            #expect(mode(file) == 0o600 && mode(services.folder.path) == 0o700)
            #expect(services.load("watcher")?.to == "0123abcd")
            #expect(ServiceCommands.lines(services) == ["watcher\tservice\tto 0123abcd"])
            let links = GrantStore(rig.paths.grants)
            #expect(links.all().allSatisfy { $0.name != "watcher" } && links.load("watcher") == nil)
            #expect(ServiceCommands.allow(["x", "--service"], services, inChat: true, sendWith: "kore-host kore") == 2 && services.load("x") == nil)
            #expect(ServiceCommands.allow(["mac", "--service"], services, inChat: false, taken: { $0 == "mac" }, sendWith: "kore-host kore") == 2)
            #expect(ServiceCommands.revoke("watcher", services, inChat: false) == 0 && services.load("watcher") == nil)
            #expect(ServiceCommands.revoke("watcher", services, inChat: false) == 1)
        }
    }
}
