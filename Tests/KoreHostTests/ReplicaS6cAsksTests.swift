import AgentTools
import Foundation
import KoreCore
import Testing

@testable import HostClient
@testable import KoreHost
@testable import LinkProtocol
@testable import src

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

    func pair(_ rig: HostRig) throws -> (HostChat, HostChat) {
        let lead = try s6c.new(rig)
        let other = try s6c.new(rig)
        rig.host.arsenalSaid("drive", lead)
        rig.host.arsenalSaid("own", other)
        s6c.switched(rig, [lead, other])
        return (lead, other)
    }

    @Test func boxChatsAskEachOtherOnTheBox() async throws {
        let (rig, backend) = try rig()
        defer { rig.finish() }
        let lead = try s6c.new(rig)
        let other = try s6c.new(rig)
        let short = AgentRefs.short(other.id)
        #expect(rig.host.owner(lead, "kore_ask", ["chat": short, "text": "which branch?"]) == .mac)
        rig.host.arsenalSaid("drive", lead)
        rig.host.arsenalSaid("own", other)
        s6c.switched(rig, [lead, other])
        #expect(rig.host.owner(lead, "kore_ask", ["chat": short, "text": "which branch?"]) == .here)
        #expect(rig.host.owner(lead, "kore_ask", ["chat": "zzzzzz", "text": "?"]) == .mac)

        let asked = await s6c.call(rig, lead, "kore_ask", ["chat": short, "text": "which branch?"])
        let id = try #require(asked.data["ask"] as? String, "\(asked.message)")
        #expect(asked.ok && asked.message.hasPrefix("Asked “"))
        let kept = try #require(rig.host.askLedger.ask(id))
        #expect(kept.delivered && kept.asker == lead.id && kept.target == other.id)
        try await until { backend.calls.contains { $0.hasPrefix("send which branch?") } }
        #expect(rig.host.owner(other, "kore_reply", ["ask": id, "text": "main"]) == .here)
        #expect(rig.host.owner(lead, "kore_wait", ["ask": id]) == .here)

        let hop = await s6c.call(rig, other, "kore_ask", ["chat": AgentRefs.short(lead.id), "text": "and you?"])
        #expect(!hop.ok && hop.message.contains("one hop"), "\(hop.message)")
        let wrong = await s6c.call(rig, lead, "kore_reply", ["ask": id, "text": "me"])
        #expect(!wrong.ok && wrong.message == "Not answered: that ask is to another chat")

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

        rig.host.arsenalSaid("watch", other)
        let low = await s6c.call(rig, lead, "kore_ask", ["chat": short, "text": "still there?"])
        #expect(!low.ok && low.message.contains("isn't at"), "\(low.message)")
    }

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

        let ledger = rig.host.askLedger
        let three = ledger.open(asker: lead.id, target: other.id, question: "3", turn: "t-3")
        rig.host.asksCancelled(asker: lead.id, turns: ["t-3"])
        #expect(ledger.ask(three.id)?.ended == .cancelled)
        #expect(ledger.answerRefusal(three.id, from: other.id, name: { _ in "Lead" }) == "Lead rolled back past that ask: it was cancelled")
    }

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
        #expect(rig.host.attention.seen(chat: hc.id, upTo: aid) == nil)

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
