import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14 S2d on the box. G2: a chat's mode ceiling ranks the same asleep (its record, as the box
/// keeps it) and awake (its live chat, after its CLI's replay says the mode it resumed in), and
/// asleep again: across both CLIs, every mode, planning, "Allow commands in Plan" and an Always
/// allow. What one chat may do to another (`noFreer`) reads the same whichever is awake. No CLI
/// runs: a stand-in replays.
@MainActor
@Suite("replica S2d on the box", .serialized)
struct ReplicaS2dBoxTests {
    struct Case: CustomStringConvertible {
        let mode: String
        let planning: Bool
        let allow: Bool
        let always: Bool
        var description: String { "\(mode)\(planning ? "+plan" : "")\(allow ? "+allow" : "")\(always ? "+always" : "")" }
    }

    typealias Rank = (id: String, unreviewed: Bool, always: Bool)

    static func cases(_ provider: ProviderDescriptor) -> [Case] {
        var out: [Case] = []
        for mode in provider.modes.map(\.id) {
            // Claude plans in its Plan mode; Codex by its switch over any permissions.
            for planning in provider.planToggle != nil ? [false, true] : [mode == "plan"] {
                for allow in [false, true] { for always in [false, true] { out.append(Case(mode: mode, planning: planning, allow: allow, always: always)) } }
            }
        }
        return out
    }

    @Test(arguments: ["claude", "codex"])
    func aChatRanksAlikeAsleepAndAwake(_ cli: String) async throws {
        let made = HostToolTests.Made()
        let (rig, _, _) = try HostToolTests().rig(made)
        defer { rig.finish() }
        let provider = try #require(Registry.provider(cli))
        rig.host.maxRunning = 1000
        var asleep: [Rank] = []
        var awake: [Rank] = []
        let cases = Self.cases(provider)
        var chats: [HostChat] = []
        for c in cases {
            let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: nil, mode: c.mode), "\(c)")
            hc.reshape {
                if provider.planToggle != nil { $0.planMode = c.planning }
                $0.planAllow = c.allow
                $0.alwaysAllowed = c.always ? true : nil
            }
            let kept = rig.host.rank(hc)
            #expect(hc.chat == nil && kept == HostDaemon.keptRank(hc.record, provider: provider), "\(c)")
            asleep.append(kept)
            // Awake: its CLI resumes and replays the mode the session was in.
            let chat = try #require(rig.host.live(hc), "\(c)")
            await chat.startOnce()
            let backend = try #require(made.backends.last)
            backend.sink.yield(.modeChanged(ModeChange(mode: hc.record.mode ?? c.mode, previous: nil, source: .session, at: Date())))
            if provider.planToggle != nil { backend.sink.yield(.planModeChanged(PlanModeChange(on: c.planning, source: .session, at: Date()))) }
            try await until { chat.controls.mode == (hc.record.mode ?? c.mode) && (provider.planToggle == nil || chat.controls.planMode == c.planning) }
            let live = rig.host.rank(hc)
            #expect(live == kept, "\(c): awake \(live), asleep \(kept)")
            awake.append(live)
            chats.append(hc)
        }
        // Each pair: whether one may be driven by the other reads the same, all awake or all
        // asleep.
        func noFreer(_ a: Rank, _ b: Rank) -> Bool {
            guard !a.always || b.always else { return false }
            return Chat.noFreer(a.id, unreviewed: a.unreviewed, than: b.id, unreviewed: b.unreviewed)
        }
        for i in cases.indices {
            for j in cases.indices {
                #expect(rig.host.noFreer(chats[i], than: chats[j]) == noFreer(asleep[i], asleep[j]), "\(cases[i]) under \(cases[j]) awake")
            }
        }
        // Asleep again: as it was, nothing raised by its time awake.
        for (i, hc) in chats.enumerated() {
            rig.host.sleep(hc)
            #expect(hc.chat == nil && rig.host.rank(hc) == asleep[i], "\(cases[i]) asleep again")
        }
        for i in cases.indices {
            for j in cases.indices where i != j {
                #expect(rig.host.noFreer(chats[i], than: chats[j]) == noFreer(asleep[i], asleep[j]), "\(cases[i]) under \(cases[j]) asleep")
            }
        }
    }
}

/// G4's F33 row: a message held at a box chat's card (another session's, held by the CLI) is
/// let in on the box as on the Mac: never by the chat that sent it (by its name, as the hold
/// names it), by another chat at Window and up, in the Mac's words.
extension HostArsenalTests {
    @Test func aHeldSenderOnTheBoxNeverLetsItselfIn() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        let other = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let socket = rig.paths.agentSocket.path
        let (sender, letter) = (try caller(rig, hc), try caller(rig, other))
        let mine = try #require(rig.host.live(hc))
        mine.adoptName("Kore-main")
        try #require(rig.host.live(other)).adoptName("Kore-2")
        let theirs = try #require(rig.host.live(target))
        var card = Approval(id: ClaudePeerHolds.cardID, title: "A message from “Kore-main” is held", detail: nil, body: nil, canAlwaysAllow: false, questions: [])
        card.held = [.init(from: "uds:/tmp/cc-socks/1.sock", name: "Kore-main")]
        theirs.approvals.apply(.approvalRequested(card))
        for chat in [hc, other] { rig.host.arsenalSaid("drive", chat) }
        let args: [String: Any] = ["chat": AgentRefs.short(target.id), "card": ClaudePeerHolds.cardID, "allow": true]

        let own = await ask("kore_answer", sender, socket: socket, args)
        #expect(!own.ok && own.text.contains("This chat sent one of the held messages: only you or another chat lets them in."), "\(own.text)")
        #expect(theirs.approvals.pending.map(\.id) == [ClaudePeerHolds.cardID])
        let let_ = await ask("kore_answer", letter, socket: socket, args)
        #expect(let_.ok && (Self.data(let_.text)["message"] as? String) == "Let in.", "\(let_.text)")
        #expect(theirs.approvals.pending.isEmpty)
    }
}

/// A stand-in CLI that keeps what it was sent, each turn ending at once.
@MainActor
final class SentStandIn: ChatBackend {
    let events: AsyncStream<ChatEvent>
    let sink: AsyncStream<ChatEvent>.Continuation
    var sent: [String] = []
    var sessionId: String? { nil }
    init() { (events, sink) = AsyncStream.makeStream() }
    func start() async throws {}
    func noteNextTurn(_ note: String) {}
    func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
        sent.append(text)
        sink.yield(.turnStarted("t-\(sent.count)", origin: .user, at: .now))
        sink.yield(.turnFinished("t-\(sent.count)", .completed, duration: .seconds(1)))
        return true
    }
    func interrupt() async {}
    func respond(to approvalID: String, _ decision: Decision) async {}
    func setMode(_ id: String) async throws {}
    func setPlanMode(_ on: Bool) async {}
    func setModel(_ id: String) async throws {}
    func setEffort(_ level: String) async {}
    func rename(_ title: String) async throws {}
    func stopAgent(_ id: String) async {}
    func agentHistory(_ id: String) async -> [ChatEvent] { [] }
    func fork(message id: String?, text: String) async throws -> ForkStart { .fresh }
    func forkAtEnd() async throws -> ForkStart { .fresh }
    func rollback(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) { ([], false) }
    func earlier() async -> (events: [ChatEvent], more: Bool)? { nil }
    func compact(instructions: String) async throws {}
    func close() async { sink.finish() }
}

/// G4's SendWake row on the box: sends at once to a box chat that sleeps start its CLI once, and
/// each reaches it once, as on the Mac.
extension HostArsenalTests {
    @Test func sendsAtOnceToASleepingBoxChatStartItOnce() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        let me = try caller(rig, hc)
        // The caller's own CLI up first: what starts from here is the target's.
        let own = try #require(rig.host.live(hc))
        await own.startOnce()
        var started: [SentStandIn] = []
        rig.host.services.backend = { _, _ in
            let backend = SentStandIn()
            started.append(backend)
            return backend
        }
        rig.host.arsenalSaid("drive", hc)
        rig.host.sleep(target)
        #expect(target.chat == nil)
        let socket = rig.paths.agentSocket.path
        let short = AgentRefs.short(target.id)
        async let one = ask("kore_send", me, socket: socket, ["chat": short, "text": "one"])
        async let two = ask("kore_send", me, socket: socket, ["chat": short, "text": "two"])
        async let three = ask("kore_send", me, socket: socket, ["chat": short, "text": "three"])
        let said = await [one, two, three]
        #expect(said.allSatisfy { $0.ok }, "\(said.map(\.text))")
        try await until { started.flatMap(\.sent).count >= 3 }
        // One CLI for the chat, every message in it once.
        #expect(started.count == 1, "\(started.count) CLIs started, sent \(started.map(\.sent)), said \(said.map(\.text)), live \(target.chat != nil)")
        let sent = started.flatMap(\.sent)
        for word in ["one", "two", "three"] { #expect(sent.filter { $0.contains(word) }.count == 1, "\(sent)") }
    }
}
