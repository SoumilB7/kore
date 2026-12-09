import AgentTools
import Foundation
import KoreCore
import Testing

@testable import HostClient
@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14 S6c on the box, its second part (F16, F30, the parity table's rows 15 and 35): from the
/// switch, asks between the box's own chats are the box's, by the Mac's rules, kept before they
/// go; and a box chat's turn ends stay news, a restart included, until a viewer says it saw them.
@Suite("replica S6c asks and attention on the box", .serialized, .ownClock, .timeLimit(.minutes(1)))
@MainActor
struct ReplicaS6cAsksTests {
    let s6c = ReplicaS6cTests()

    func rig() throws -> (HostRig, StreamStandIn) {
        let rig = try s6c.rig()
        let backend = StreamStandIn()
        rig.host.services.backend = { _, _ in backend }
        return (rig, backend)
    }

    /// Two box chats, switched: one at Workspace asks, one at Own is asked.
    func pair(_ rig: HostRig) throws -> (HostChat, HostChat) {
        let lead = try s6c.new(rig)
        let other = try s6c.new(rig)
        rig.host.arsenalSaid("drive", lead)
        rig.host.arsenalSaid("own", other)
        s6c.switched(rig, [lead, other])
        return (lead, other)
    }

    /// F16 (row 15): asked, held until the asked chat can take it, sent once with how to answer,
    /// answered back; one hop while answering; `kore_wait` on it says how it ended. Before the
    /// switch it's the Mac's.
    @Test func boxChatsAskEachOtherOnTheBox() async throws {
        let (rig, backend) = try rig()
        defer { rig.finish() }
        let lead = try s6c.new(rig)
        let other = try s6c.new(rig)
        let short = AgentRefs.short(other.id)
        #expect(!rig.host.answersHere(lead, "kore_ask", ["chat": short, "text": "which branch?"], mac: true))
        rig.host.arsenalSaid("drive", lead)
        rig.host.arsenalSaid("own", other)
        s6c.switched(rig, [lead, other])
        #expect(rig.host.answersHere(lead, "kore_ask", ["chat": short, "text": "which branch?"], mac: true))
        // A chat the box hasn't: the Mac's.
        #expect(!rig.host.answersHere(lead, "kore_ask", ["chat": "zzzzzz", "text": "?"], mac: true))

        let asked = await s6c.call(rig, lead, "kore_ask", ["chat": short, "text": "which branch?"])
        let id = try #require(asked.data["ask"] as? String, "\(asked.message)")
        #expect(asked.ok && asked.message.hasPrefix("Asked “"))
        let kept = try #require(rig.host.askLedger.ask(id))
        #expect(kept.delivered && kept.asker == lead.id && kept.target == other.id)
        try await until { backend.calls.contains { $0.hasPrefix("send which branch?") } }
        #expect(rig.host.answersHere(other, "kore_reply", ["ask": id, "text": "main"], mac: true))
        #expect(rig.host.answersHere(lead, "kore_wait", ["ask": id], mac: true))

        // One hop: the asked chat asks no one until it has answered.
        let hop = await s6c.call(rig, other, "kore_ask", ["chat": AgentRefs.short(lead.id), "text": "and you?"])
        #expect(!hop.ok && hop.message.contains("one hop"), "\(hop.message)")
        let wrong = await s6c.call(rig, lead, "kore_reply", ["ask": id, "text": "me"])
        #expect(!wrong.ok && wrong.message == "Not answered: that ask is to another chat")

        // A wait held open hears the answer when it comes, not at its timeout.
        let held = Task { @MainActor in await s6c.call(rig, lead, "kore_wait", ["ask": id, "timeout": 1]).data["timedOut"] as? Bool }
        try await until { rig.host.boxArsenal.askWaits[id]?.isEmpty == false }
        let answered = await s6c.call(rig, other, "kore_reply", ["ask": id, "text": "main"])
        #expect(answered.ok && answered.message == "Answered “\(HostDaemon.title(lead.title))”.", "\(answered.message)")
        #expect(await held.value == false)
        let again = await s6c.call(rig, other, "kore_reply", ["ask": id, "text": "main"])
        #expect(!again.ok && again.message == "Not answered: that ask was answered already")
        let waited = await s6c.call(rig, lead, "kore_wait", ["ask": id])
        #expect(waited.data["state"] as? String == "answered" && waited.data["answer"] as? String == "main" && waited.data["timedOut"] as? Bool == false)
        let notMine = await s6c.call(rig, other, "kore_wait", ["ask": id])
        #expect(!notMine.ok && notMine.message == "This chat made no ask with that id.")

        // Below Own, the asked chat isn't asked.
        rig.host.arsenalSaid("watch", other)
        let low = await s6c.call(rig, lead, "kore_ask", ["chat": short, "text": "still there?"])
        #expect(!low.ok && low.message.contains("isn't at"), "\(low.message)")
    }

    /// A reply's file from the replier's own folder lands in the asker's inbox, by fetch's rules.
    @Test func aReplyCarriesAFileIntoTheAskersInbox() async throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        let (lead, other) = try pair(rig)
        try Data("notes".utf8).write(to: rig.folder.appendingPathComponent("notes.txt"))
        let asked = await s6c.call(rig, lead, "kore_ask", ["chat": AgentRefs.short(other.id), "text": "the notes?"])
        let id = try #require(asked.data["ask"] as? String)
        let secret = await s6c.call(rig, other, "kore_reply", ["ask": id, "text": "here", "path": ".env"])
        #expect(!secret.ok && secret.message.contains("looks like a secret"), "\(secret.message)")
        let outside = await s6c.call(rig, other, "kore_reply", ["ask": id, "text": "here", "path": "/etc/hosts"])
        #expect(!outside.ok && outside.message.contains("isn't in this chat's folder"), "\(outside.message)")
        let replied = await s6c.call(rig, other, "kore_reply", ["ask": id, "text": "here", "path": "notes.txt"])
        #expect(replied.ok && replied.message.hasSuffix(", with notes.txt."), "\(replied.message)")
        let landed = rig.folder.appendingPathComponent(".kore/inbox/notes.txt")
        #expect(FileManager.default.fileExists(atPath: landed.path) && rig.host.askLedger.ask(id)?.file?.hasSuffix("/notes.txt") == true)
    }

    /// An ask ends unanswered: its 30 minutes run out, the chat it was for closes, or its asker
    /// rolls back past the turn it was asked in; each said, and a wait says how.
    @Test func anAskEndsWithoutAnAnswer() async throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        let (lead, other) = try pair(rig)
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        var now = start
        HostChat.now = { now }
        defer { HostChat.now = Date.init }
        let short = AgentRefs.short(other.id)

        let first = await s6c.call(rig, lead, "kore_ask", ["chat": short, "text": "1"])
        let one = try #require(first.data["ask"] as? String)
        now = start.addingTimeInterval(Double(HostAskLedger.lifetime) / 1000)
        rig.host.expireAsks()
        #expect(rig.host.askLedger.ask(one)?.ended == .expired)
        let late = await s6c.call(rig, other, "kore_reply", ["ask": one, "text": "x"])
        #expect(late.message == "Not answered: that ask expired (30 min)")
        let expired = await s6c.call(rig, lead, "kore_wait", ["ask": one])
        #expect(expired.data["state"] as? String == "expired")

        let second = await s6c.call(rig, lead, "kore_ask", ["chat": short, "text": "2"])
        let two = try #require(second.data["ask"] as? String)
        rig.host.close(other)
        #expect(rig.host.askLedger.ask(two)?.ended == .gone)

        // A rollback past its turn: cancelled, and said so to a late answer.
        let ledger = rig.host.askLedger
        let three = ledger.open(asker: lead.id, target: other.id, question: "3", turn: "t-3")
        rig.host.asksCancelled(asker: lead.id, turns: ["t-3"])
        #expect(ledger.ask(three.id)?.ended == .cancelled)
        #expect(ledger.answerRefusal(three.id, from: other.id, name: { _ in "Lead" }) == "Lead rolled back past that ask: it was cancelled")
    }

    /// F30: a box chat's turn end stays news across a restart, under the same ids, until a
    /// viewer says it saw it (`attn.ack`); then no viewer is told it again, and each is told it
    /// was seen. The wire: any viewer may say so; the Mac doesn't take it for its own chats.
    @Test func aTurnEndStaysNewsUntilAViewerSawIt() async throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        let hc = try s6c.new(rig)
        let other = try s6c.new(rig)
        _ = rig.host.attention.turnEnded(hc, turn: "t-1", outcome: .completed)
        _ = rig.host.attention.turnEnded(other, turn: "t-2", outcome: .completed)
        let aid = rig.host.attention.ledger.aid
        rig.restart()
        rig.host.services.backend = { _, _ in StreamStandIn() }
        try rig.host.start()
        #expect(rig.host.attention.ledger.aid == aid)
        guard case .attnState(_, _, let recent) = rig.host.attention.ledger.state(after: 0) else { return #expect(Bool(false)) }
        #expect(recent.map(\.turnId) == ["t-1", "t-2"])

        let seen = s6c.apply(rig, .attnAck, ControlArgs(chatId: hc.id, seen: aid))
        #expect(seen.ok)
        guard case .attnState(_, _, let left) = rig.host.attention.ledger.state(after: 0) else { return #expect(Bool(false)) }
        #expect(left.map(\.turnId) == ["t-2"] && rig.host.attention.ledger.aid == aid + 1)
        // Seen again: nothing more to say.
        #expect(rig.host.attention.seen(chat: hc.id, upTo: aid) == nil)

        // A Mac holding that turn end as news lets it go.
        var mac = BoxAttention()
        let turn = AttnTurn(chatId: hc.id, provider: "claude", window: "work", chatTitle: "a", turnId: "t-1", outcome: .finished, at: 1)
        _ = mac.event(.turn, item: nil, key: nil, turn: turn, followed: { _ in false })
        #expect(mac.mark(hc.id) == .finished)
        _ = mac.event(.seen, item: nil, key: hc.id, turn: turn, followed: { _ in false })
        #expect(mac.mark(hc.id) == nil)

        #expect(ControlKind.attnAck.route == .layout(.attnAck) && LinkAsk.allows(.attnAck))
        #expect(LinkPolicy.checkBox(.attnAck, ControlArgs(chatId: hc.id), nil, control: .standard) != .allow)
        #expect(LinkPolicy.checkBox(.attnAck, ControlArgs(chatId: hc.id, seen: 3), nil, control: .standard) == .allow)
    }
}
