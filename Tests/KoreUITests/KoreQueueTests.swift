import Foundation
import KoreCore
@testable import src
import Testing

@testable import KoreUI

/// Kore's queue (the owner, 2026-12-03): a message sent with ⌘↩, or queued by another chat, is
/// Kore's to hold, not the CLI's: kept in the chat's record, shown queued, and sent as an
/// ordinary message once the chat's work has really ended (its turn, background work, a card),
/// one per turn, in order. A relaunch, a Stop, a closed tab or Kore's restart loses none of it,
/// and nothing goes back to the composer.
extension ArsenalMessagesTests {
    /// A chat resumed on `session`, its history in.
    func queueChat(_ cli: String, _ session: String) async throws -> (Chat, Backend) {
        let backend = Backend(session: session, onStart: [.replayed([])])
        let chat = try await chat(cli, backend, resume: session)
        return (chat, backend)
    }

    /// The owner's message, as Return (`queue` false) or ⌘↩ sends it.
    func type(_ chat: Chat, _ text: String, queue: Bool = false) async {
        chat.draft = text
        chat.send(queue: queue)
        await settle()
    }

    func shell(_ id: String) -> ChatEvent {
        .commandStarted(ActiveCommand(id: id, kind: .shell, title: id, startedAt: .now, owner: .main))
    }

    static let card = Approval(id: "r1", title: "Allow git push?", detail: nil, body: "git push", canAlwaysAllow: false, questions: [])

    /// Held through background work and a card; sent at the work's real end, its row gone.
    @Test(arguments: clis)
    func aQueuedMessageWaitsForTheWorksRealEnd(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let (b, backend) = try await queueChat(cli, "q-\(cli)")
        await type(b, "build it")
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        await type(b, "then test it", queue: true)
        #expect(b.heldSends.map(\.text) == ["then test it"] && backend.sent == ["build it"] && b.draft.isEmpty)
        #expect(b.transcript.log.queued.map(\.id) == b.heldSends.map(\.id), "its row shows queued")
        #expect(ArsenalRecords.read("q-\(cli)")?.queue.map(\.text) == ["then test it"], "kept in the record")
        // The turn ends with a shell running in the background: still held.
        backend.sink.yield(shell("c1"))
        backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
        await settle()
        #expect(b.heldCount == 1 && backend.sent == ["build it"])
        // Its end wakes the agent; a card comes in that turn: still held.
        backend.sink.yield(.commandEnded(id: "c1", .completed, at: .now))
        backend.sink.yield(.turnStarted("t2", origin: .agentFinished, at: .now))
        backend.sink.yield(.approvalRequested(Self.card))
        await settle()
        rig.tick()
        await settle()
        #expect(b.heldCount == 1 && backend.sent == ["build it"])
        backend.sink.yield(.approvalWithdrawn("r1"))
        backend.sink.yield(.turnFinished("t2", .completed, duration: nil))
        #expect(await until { backend.sent == ["build it", "then test it"] }, "\(backend.sent)")
        #expect(b.heldCount == 0 && b.transcript.log.queued.isEmpty && ArsenalRecords.read("q-\(cli)")?.queue.isEmpty != false)
    }

    /// Return sends now, into the running turn; queued ones go one per turn, in order, a chat's
    /// with its sender's tag and report-to, the owner's with none.
    @Test(arguments: clis)
    func nowGoesAtOnceAndTheQueueGoesInOrderOnePerTurn(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let (b, backend) = try await queueChat(cli, "o-\(cli)")
        let lead = try await chat(cli, Backend(session: "lead-session"), resume: "lead-session")
        let find = Chat.arsenalChat
        defer { Chat.arsenalChat = find }
        Chat.arsenalChat = { $0 == lead.arsenalSenderKey ? lead : nil }
        await type(b, "build it")
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        await type(b, "one", queue: true)
        _ = b.arsenalSend("two", from: "Kore-main", sender: Self.lead, reportTo: lead.id, when: .queue, done: nil)
        await type(b, "now")
        #expect(backend.sent == ["build it", "now"] && b.queuedCount == 1 && b.heldSends.map(\.text) == ["one", "two"])
        #expect(b.transcript.log.queued.map(\.entry.text) == ["one", "two", "now"])
        #expect(b.transcript.log.queued.first { $0.entry.text == "two" }?.entry.sender?.key == Self.lead.key, "its tag")
        // Its CLI takes "now" into the turn; the turn ends: "one" goes, alone.
        backend.sink.yield(.queuedMessage(id: try #require(backend.ids.last ?? nil), .inTurn(after: nil)))
        backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
        #expect(await until { backend.sent == ["build it", "now", "one"] }, "\(backend.sent)")
        await settle()
        #expect(backend.sent.count == 3 && b.arsenalReportTo == nil)
        backend.sink.yield(.turnStarted("t2", origin: .user, at: .now))
        backend.sink.yield(.turnFinished("t2", .completed, duration: nil))
        #expect(await until { backend.sent.last == "two" }, "\(backend.sent)")
        #expect(b.arsenalReportTo == lead.id && b.arsenalRecord.reportTo == Self.lead.key)
    }

    /// What its CLI let go unsent (a relaunch, a Stop, Codex's turn ending before it took a
    /// steer) is Kore's to hold, never the composer's; sent once the work ends.
    @Test(arguments: clis)
    func whatItsCLIDroppedIsHeldNotPutBackInTheComposer(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let (b, backend) = try await queueChat(cli, "d-\(cli)")
        await type(b, "build it")
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        await type(b, "and the docs")
        let id = try #require(backend.ids.last ?? nil)
        backend.sink.yield(.queuedMessage(id: id, .dropped))
        await settle()
        #expect(b.draft.isEmpty && b.queuedCount == 0 && b.heldSends.map(\.id) == [id] && b.heldSends.first?.text == "and the docs")
        #expect(b.transcript.log.queued.map(\.id) == [id], "still shown queued")
        backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
        #expect(await until { backend.sent == ["build it", "and the docs", "and the docs"] }, "\(backend.sent)")
        #expect(b.heldCount == 0 && b.draft.isEmpty)
    }

    /// A Stop holds the queue: nothing starts by itself after it; the next turn's end sends it.
    @Test(arguments: clis)
    func aStopHoldsTheQueueUntilATurnRunsAgain(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let (b, backend) = try await queueChat(cli, "s-\(cli)")
        await type(b, "build it")
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        await type(b, "later", queue: true)
        b.stop()
        backend.sink.yield(.turnFinished("t1", .interrupted, duration: nil))
        await settle()
        rig.tick()
        await settle()
        #expect(backend.sent == ["build it"] && b.heldCount == 1)
        await type(b, "go on")
        backend.sink.yield(.turnStarted("t2", origin: .user, at: .now))
        backend.sink.yield(.turnFinished("t2", .completed, duration: nil))
        #expect(await until { backend.sent == ["build it", "go on", "later"] }, "\(backend.sent)")
    }

    /// A closed tab keeps its queue, what its CLI still held with it, in order; reopened, the
    /// chat sends them as its work ends, each one turn.
    @Test(arguments: clis)
    func aClosedTabKeepsItsQueueAndSendsItOnceOpenAgain(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let (b, backend) = try await queueChat(cli, "c-\(cli)")
        await type(b, "build it")
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        await type(b, "after", queue: true)
        await type(b, "mid")
        b.close()
        await settle()
        #expect(ArsenalRecords.read("c-\(cli)")?.queue.map(\.text) == ["after", "mid"])
        // Opened again (History, or Kore's next run): its history, then the queue.
        let (again, cliAgain) = try await queueChat(cli, "c-\(cli)")
        #expect(await until { cliAgain.sent == ["after"] }, "\(cliAgain.sent)")
        #expect(again.transcript.log.queued.map(\.entry.text) == ["mid"] && again.draft.isEmpty)
        cliAgain.sink.yield(.turnStarted("t9", origin: .user, at: .now))
        cliAgain.sink.yield(.turnFinished("t9", .completed, duration: nil))
        #expect(await until { cliAgain.sent == ["after", "mid"] }, "\(cliAgain.sent)")
        #expect(ArsenalRecords.read("c-\(cli)")?.queue.isEmpty != false)
    }

    /// Kore's restart: a record's queue (a chat's message, with its report-to) is shown with
    /// its tag and sent once the restored chat is idle, its sender told when its work ends.
    @Test(arguments: clis)
    func aRestoredQueueGoesWithItsTagAndReportTo(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        var record = ArsenalRecord()
        record.queue = [HeldSend(id: "h1", text: "From Kore-main: item D", sender: Self.lead, reportTo: "lead-session")]
        ArsenalRecords.write(record, key: "r-\(cli)")
        let lead = try await chat(cli, Backend(session: "lead-session"), resume: "lead-session")
        let (send, find) = (Chat.arsenalReportSend, Chat.arsenalChat)
        defer { (Chat.arsenalReportSend, Chat.arsenalChat) = (send, find) }
        var heard: [MessageSender] = []
        Chat.arsenalChat = { $0 == lead.arsenalSenderKey ? lead : nil }
        Chat.arsenalReportSend = { _, _, report in heard.append(report) }
        let (b, backend) = try await queueChat(cli, "r-\(cli)")
        #expect(await until { backend.sent == ["From Kore-main: item D"] }, "\(backend.sent)")
        #expect(b.transcript.entries.last { $0.kind == .user }?.sender?.key == Self.lead.key && b.arsenalReportTo == lead.id)
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        backend.sink.yield(.text("a1", .answer, "D is done."))
        backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
        #expect(await until { heard.count == 1 })
        #expect(heard.first?.outcome == .endedTurn && heard.first?.last == "D is done.")
    }

    /// A held row's Send now, Edit and Delete: Send now goes into the running turn; Edit takes
    /// the owner's own back to the composer; Delete never sends it.
    @Test(arguments: clis)
    func aHeldRowsSendNowEditAndDelete(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let (b, backend) = try await queueChat(cli, "e-\(cli)")
        await type(b, "build it")
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        await type(b, "first", queue: true)
        await type(b, "second", queue: true)
        await type(b, "third", queue: true)
        let ids = b.heldSends.map(\.id)
        b.deleteHeld(ids[0])
        b.sendHeldNow(ids[1])
        await settle()
        #expect(backend.sent == ["build it", "second"] && b.queuedCount == 1, "\(backend.sent)")
        b.editHeld(ids[2])
        #expect(b.draft == "third" && b.heldCount == 0 && ArsenalRecords.read("e-\(cli)")?.queue.isEmpty != false)
    }
}
