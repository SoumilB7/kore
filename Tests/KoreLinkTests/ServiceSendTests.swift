import AgentTools
import AppKit
import CryptoKit
import Foundation
import KoreCore
import KoreTrust
import LocalAuthentication
import Security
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
        /// This Mac's approval key in the test: the one key its approvals are signed with (Touch ID
        /// in Kore).
        static let approver = SoftwareIdentity()
        final class Cards {
            var shown: [DeviceCardInfo] = []
            var allow = true
            /// Left showing (the owner away): `answer` answers it later.
            var hold = false
            var answer: (@MainActor (Bool) -> Void)?
            var dismissed = 0
        }

        /// The rig, its test process outside every chat (the rig's caller CLI is this test's parent).
        func rig(_ past: [SessionSummary] = [], cli: String = "claude", outside: Bool = true) async throws -> (Rig, Cards) {
            let rig = try Rig(past, callerCLI: cli)
            if outside { AgentPasses.shared.ended(getppid()) }
            try? FileManager.default.removeItem(at: AgentChannel.serviceGrants.folder)
            AgentChannel.serviceLimits = ServiceLimits()
            AgentChannel.serviceIdentity = { (Self.me.device, Self.me.signer) }
            AgentChannel.serviceApprover = { Self.approver }
            let cards = Cards()
            let asks = DeviceAsks()
            asks.present = { info, answer in
                cards.shown.append(info)
                if cards.hold { cards.answer = answer } else { answer(cards.allow) }
            }
            asks.dismiss = { cards.dismissed += 1 }
            AgentChannel.serviceAsks = { asks }
            AgentChannel.servicePhones = { [] }
            AgentChannel.serviceBook = { [] }
            AgentChannel.serviceUnvouched = { [] }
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
            let signature = try (signer ?? Self.approver).sign(made.approval.digest)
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

        /// An owner phone linked to this Mac, as `servicePhones` lists it: what it was told.
        @MainActor final class Phone {
            let device = UUID()
            let raise = SoftwareIdentity()
            var told: [Data] = []
            var asks: [ServiceWire.Ask] { told.compactMap { DevicesWire.decode(ServiceWire.Ask.self, $0) }.filter { $0.t == ServiceWire.ask } }
            var overs: [String] { told.compactMap { DevicesWire.decode(ServiceWire.Answer.self, $0) }.filter { $0.t == ServiceWire.answer && $0.by == nil }.map(\.id) }
            func entry(_ name: String) -> AgentChannel.ServicePhone { .init(device: device, name: name, key: raise.publicKey) { [weak self] in self?.told.append($0) } }
            /// Its answer as the phone sends it: signed with its fingerprint key, or a Deny.
            func answer(_ ask: ServiceWire.Ask, allow: Bool, key: SoftwareIdentity? = nil, by: UUID? = nil) throws -> ServiceWire.Answer {
                guard allow else { return .init(id: ask.id, by: nil, signature: nil) }
                var approval = ask.approval
                approval.by = by ?? device
                return .init(id: ask.id, by: by ?? device, signature: try (key ?? raise).sign(approval.digest))
            }
        }

        func until(_ done: () -> Bool) async {
            for _ in 0..<20000 where !done() { await Task.yield() }
        }

        /// `kore allow --service` while away: the ask goes to the owner's phones too. A phone's
        /// Allow, signed with its fingerprint key, keeps the pass (signed by it) and closes this
        /// Mac's card; a phone's Deny ends it as a Deny here does; this Mac's answer first tells the
        /// phones it's over; an answer that doesn't check, or from a phone not asked, keeps nothing.
        @Test func aPhoneAllowsAMacServiceAndTheFirstAnswerWins() async throws {
            let (rig, cards) = try await rig()
            defer { finish(rig) }
            let pixel = Phone(), other = Phone()
            AgentChannel.servicePhones = { [pixel.entry("Pixel")] }
            cards.hold = true
            func allow(_ name: String) -> Task<AgentLine?, Never> {
                Task { await say(rig, ["type": "hello", "proto": 1, "client": "kore", "allow": ["name": name]])[0] }
            }
            // Allowed on the phone.
            let first = allow("watcher")
            await until { pixel.asks.count == 1 && cards.answer != nil }
            let ask = try #require(pixel.asks.first)
            #expect(ask.approval.machine == Self.me.device && ask.approval.name == "watcher" && ask.approval.to == nil && !ask.replaces && !ask.machineName.isEmpty)
            // One not asked, and one signed by another key: nothing.
            AgentChannel.servicePhoneAnswered(other.device, try other.answer(ask, allow: true))
            AgentChannel.servicePhoneAnswered(pixel.device, try pixel.answer(ask, allow: true, by: other.device))
            #expect(pixel.overs.contains(ask.id))
            let forged = await first.value
            #expect(forged?["type"] as? String == "bye" && forged?["message"] as? String == "Pixel's answer didn't check: nothing was allowed.", "\(String(describing: forged?.object))")
            #expect(AgentChannel.serviceGrants.load("watcher") == nil && cards.dismissed == 1)
            let second = allow("watcher")
            await until { pixel.asks.count == 2 }
            let again = try #require(pixel.asks.last)
            AgentChannel.servicePhoneAnswered(pixel.device, try pixel.answer(again, allow: true))
            let allowed = await second.value
            #expect((allowed?["message"] as? String)?.hasPrefix("allowed service watcher on this Mac (on Pixel): sends to") == true, "\(String(describing: allowed?.object))")
            let grant = try #require(AgentChannel.serviceGrants.load("watcher"))
            #expect(grant.by == pixel.device.uuidString.lowercased())
            #expect(ServicePasses.unapproved(grant, machine: Self.me.device) { $0 == pixel.device ? pixel.raise.publicKey : nil } == nil)
            #expect(cards.dismissed == 2 && pixel.overs.contains(again.id))
            // Denied on the phone.
            let third = allow("other")
            await until { pixel.asks.count == 3 }
            AgentChannel.servicePhoneAnswered(pixel.device, try pixel.answer(pixel.asks[2], allow: false))
            #expect(await third.value?["message"] as? String == "Not allowed on Pixel.")
            #expect(AgentChannel.serviceGrants.load("other") == nil)
            // This Mac's card first: the phone hears it's over, its late Allow changes nothing.
            cards.answer = nil
            let fourth = allow("mine")
            await until { pixel.asks.count == 4 && cards.answer != nil }
            let mine = pixel.asks[3]
            cards.answer?(true)
            let kept = await fourth.value
            #expect((kept?["message"] as? String)?.hasPrefix("allowed service mine on this Mac: sends to") == true)
            #expect(pixel.overs.contains(mine.id))
            AgentChannel.servicePhoneAnswered(pixel.device, try pixel.answer(mine, allow: true))
            #expect(AgentChannel.serviceGrants.load("mine")?.by == Self.me.device.uuidString.lowercased())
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

        /// Each send counts once: 10 a minute a service (its hello counts nothing); a wrong pass
        /// counts against the process that tried, never the service.
        @Test func aMinutesRate() async throws {
            let (rig, _) = try await rig()
            defer { finish(rig) }
            let id = AgentReads.short(rig.caller.id.uuidString)
            let pass = try grant("chatty")
            let wrong = await call(rig, "chatty", "wrong", [])
            #expect(wrong[0]?["type"] as? String == "bye")
            let lines = await call(rig, "chatty", pass, (0...ServiceLimits.perMinute).map { sendTo(id, "m\($0)", when: "queue") })
            #expect(lines.dropFirst().prefix(ServiceLimits.perMinute).allSatisfy { $0?["ok"] as? Bool == true }, "\(lines.map { $0?.object as Any })")
            #expect(lines.last??["code"] as? String == "limit")
            let quiet = try grant("quiet")
            let other = await call(rig, "quiet", quiet, [sendTo(id, "mine", when: "queue")])
            #expect(other[1]?["ok"] as? Bool == true)
        }

        /// Its approval is the approval key's: one signed with the Mac's identity key (its file key
        /// mid-handover too) sends nothing; a revoked pass put back sends nothing; a launcher is
        /// never a `--from`; the card says plainly when any program may use the pass.
        @Test func onlyTheApprovalKeySignsAndRevokedStaysRevoked() async throws {
            let (rig, cards) = try await rig()
            defer { finish(rig) }
            let id = AgentReads.short(rig.caller.id.uuidString)
            let identity = try grant("identity", signer: Self.me.signer)
            let signed = await call(rig, "identity", identity, [])
            #expect(signed[0]?["type"] as? String == "bye" && signed[0]?["message"] as? String == AgentChannel.serviceDeniedLine)
            let pass = try grant("watcher")
            let file = AgentChannel.serviceGrants.folder.appendingPathComponent("watcher.json")
            let copy = try Data(contentsOf: file)
            #expect(AgentChannel.serviceGrants.revoke("watcher"))
            try copy.write(to: file)
            let back = await call(rig, "watcher", pass, [sendTo(id, "x", when: "queue")])
            #expect(back[0]?["type"] as? String == "bye")
            let shell = await say(rig, ["type": "hello", "proto": 1, "client": "kore", "allow": ["name": "x", "from": "/bin/zsh"]])[0]
            #expect((shell?["message"] as? String)?.contains("never a shell, an interpreter or a launcher") == true, "\(String(describing: shell?.object))")
            let any = await say(rig, ["type": "hello", "proto": 1, "client": "kore", "allow": ["name": "any"]])[0]
            #expect(any?["type"] as? String == "allowed")
            #expect(cards.shown.last?.facts?.first { $0.name == "From" }?.value == ServicePasses.anyProgramLine)
            #expect(cards.shown.last?.note.contains(ServicePasses.anyProgramLine) == true)
        }

        /// FG1-1: a phone counts only once this Mac's approval key vouched for it (Touch ID). A
        /// phone written into the book (a file its user can write), with a key of the writer's,
        /// signs nothing that sends: not alone, not with a vouch by another key, not once its
        /// fingerprint key changed. Vouched on the card, its approvals send; asked once a launch.
        @Test func aPhoneTheBookAloneNamesAllowsNothing() async throws {
            let (rig, cards) = try await rig()
            defer { finish(rig) }
            let id = AgentReads.short(rig.caller.id.uuidString)
            let raise = SoftwareIdentity()
            var phone = DeviceRecord(
                id: UUID(), name: "Pixel", kind: .phone, abilities: [.read, .ask], identityKey: SoftwareIdentity().publicKey, nodeKeys: ["nodekey:1"],
                userId: 1, fqdn: "pixel.ts.net", raiseKey: raise.publicKey, issuedBy: Self.me.device, added: Date())
            AgentChannel.serviceBook = { [phone] }
            func phoneGrant(_ name: String) throws -> String {
                var made = ServicePasses.asked(ServiceRequest(name: name, to: nil, from: nil), to: nil, machine: Self.me.device, now: Date())
                made.approval.by = phone.id
                try AgentChannel.serviceGrants.save(ServiceGrant(made.approval, pass: made.pass, toTitle: nil, signature: try raise.sign(made.approval.digest)))
                return made.pass
            }
            let pass = try phoneGrant("planted")
            #expect(AgentChannel.serviceKey(phone.id) == nil)
            let alone = await call(rig, "planted", pass, [sendTo(id, "x", when: "queue")])
            #expect(alone[0]?["type"] as? String == "bye" && alone[0]?["message"] as? String == AgentChannel.serviceDeniedLine, "\(String(describing: alone[0]?.object))")
            // Vouched by a key that isn't this Mac's approval key: nothing.
            phone.approverProof = try SoftwareIdentity().sign(ServiceApproval.phoneDigest(phone: phone.id, raiseKey: raise.publicKey))
            #expect(AgentChannel.serviceKey(phone.id) == nil)
            // Vouched on the card (this Mac's approval key, Touch ID in Kore).
            phone.approverProof = nil
            AgentChannel.serviceUnvouched = { [phone] }
            var written: Data?
            AgentChannel.serviceBookVouch = { device, key, proof in
                guard device == phone.id, key == raise.publicKey else { return false }
                written = proof
                return true
            }
            let wasOn = AgentGrants.enabled
            AgentGrants.setEnabled(true)
            defer { AgentGrants.setEnabled(wasOn) }
            AgentChannel.servicePhoneVouch(force: true)
            #expect(cards.shown.last?.title == "Let Pixel allow services?")
            #expect(cards.shown.last?.facts?.first?.value == ServiceApproval.keyPrint(raise.publicKey))
            await until { written != nil }
            phone.approverProof = written
            #expect(AgentChannel.serviceKey(phone.id) == raise.publicKey)
            let vouched = await call(rig, "planted", pass, [sendTo(id, "now it may", when: "queue")])
            #expect(vouched[1]?["ok"] as? Bool == true, "\(String(describing: vouched[1]?.object))")
            // Asked once a launch.
            let shown = cards.shown.count
            AgentChannel.servicePhoneVouch(force: true)
            #expect(cards.shown.count == shown)
            // A new fingerprint key isn't the one vouched for.
            phone.raiseKey = SoftwareIdentity().publicKey
            #expect(AgentChannel.serviceKey(phone.id) == nil)
            AgentChannel.serviceBookVouch = { _, _, _ in false }
        }

        /// Launchers by name and by bytes: a renamed copy of an interpreter, or a link to one, is one.
        @Test func aRenamedLauncherIsStillALauncher() throws {
            for name in ["npx", "uv", "uvx", "go", "tmux", "ssh", "python3.12", "node22", "pnpm", "deno", "sudo", "git"] {
                #expect(ServiceCaller.launcher("/opt/x/" + name), "\(name)")
            }
            #expect(!ServiceCaller.launcher("/opt/x/slack-watch"))
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-launchers-\(UUID().uuidString.prefix(6))")
            let bin = folder.appendingPathComponent("bin"), mine = folder.appendingPathComponent("mine")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try Data("#!interp one\n".utf8).write(to: bin.appendingPathComponent("python3"))
            try Data("#!interp one\n".utf8).write(to: mine.appendingPathComponent("watcher"))
            try Data("#!interp two\n".utf8).write(to: mine.appendingPathComponent("other"))
            try FileManager.default.linkItem(at: bin.appendingPathComponent("python3"), to: mine.appendingPathComponent("linked"))
            #expect(ServiceCaller.launcherCopy(mine.appendingPathComponent("watcher").path, folders: [bin.path]))
            #expect(ServiceCaller.launcherCopy(mine.appendingPathComponent("linked").path, folders: [bin.path]))
            #expect(!ServiceCaller.launcherCopy(mine.appendingPathComponent("other").path, folders: [bin.path]))
            // A Mac's own shell, copied under another name: the same bytes as /bin/zsh.
            let copy = mine.appendingPathComponent("helper")
            try FileManager.default.copyItem(atPath: "/bin/zsh", toPath: copy.path)
            #expect(ServiceCaller.launcher(copy.path))
        }

        /// The approval key is an enclave key that signs only with the owner there: one that signs
        /// without them (made without user presence) is refused, never used. (Making the real one
        /// would ask for Touch ID, so the test only reads keys.)
        @Test func anUngatedKeyIsNeverTheApprovalKey() throws {
            guard SecureEnclave.isAvailable else { return }
            let ungated = try SecureEnclave.P256.Signing.PrivateKey()
            #expect(throws: EnclaveApprovalKey.Failure.self) { try EnclaveApprovalKey(blob: ungated.dataRepresentation) }
        }

        /// The side finding: a kept key is used only when its rule is Kore's own (Touch ID or the
        /// Mac's password for each signature). One gated by an app password (signed by whoever
        /// knows it, with nobody there), or by the passcode alone, is refused (presence or an app
        /// password isn't a rule the system makes). Kore's own is read and taken. (A locked Mac
        /// makes no key: nothing to check then.)
        @Test func aKeyWithAnotherRuleIsNeverTheApprovalKey() throws {
            guard SecureEnclave.isAvailable, let kore = try? EnclaveApprovalKey.make() else { return }
            #expect(EnclaveApprovalKey.koreRule != nil && EnclaveApprovalKey.rule(of: kore.blob) == EnclaveApprovalKey.koreRule)
            #expect(try EnclaveApprovalKey(blob: kore.blob).publicKey == kore.publicKey)
            let password = LAContext()
            password.setCredential(Data("pw".utf8), type: .applicationPassword)
            let flags: [SecAccessControlCreateFlags] = [[.privateKeyUsage, .applicationPassword], [.privateKeyUsage, .userPresence, .or, .applicationPassword], [.privateKeyUsage, .devicePasscode]]
            for rule in flags {
                guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, rule, nil) else { continue }
                guard let other = try? SecureEnclave.P256.Signing.PrivateKey(accessControl: access, authenticationContext: password) else { continue }
                #expect(EnclaveApprovalKey.rule(of: other.dataRepresentation) != EnclaveApprovalKey.koreRule, "\(rule)")
                #expect(throws: EnclaveApprovalKey.Failure.self, "\(rule)") { try EnclaveApprovalKey(blob: other.dataRepresentation) }
            }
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
            // Revoked here: no cue. Gone another way: "removed", once.
            #expect(ArsenalServices.items().isEmpty)
            try grant("cron")
            _ = ArsenalServices.items()
            try FileManager.default.removeItem(at: AgentChannel.serviceGrants.folder.appendingPathComponent("cron.json"))
            let gone = ArsenalServices.items()
            #expect(gone.last?.key == "1 removed" && gone.last?.children.first?.title == "cron", "\(gone.map(\.title))")
            #expect(ArsenalServices.items().isEmpty)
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
