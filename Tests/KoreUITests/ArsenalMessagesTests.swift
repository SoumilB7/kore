import Foundation
import KoreCore
@testable import src
import Testing

@testable import KoreUI

/// Arsenal's messages and reports (arsenal-messages.html, the owner 2026-12-02): another chat's
/// message keeps its text for the CLI with its sender beside it; reports wait in the parent's
/// record and reach its agent with a tool's result, or one wake when it's idle; Kore's own record
/// keeps senders and chips across a relaunch, a compaction, a fork and a rollback.
@MainActor
@Suite("Arsenal messages and reports", .serialized)
struct ArsenalMessagesTests {
    static let folder = URL(fileURLWithPath: "/tmp/kore-arsenal-messages")
    nonisolated static let clis = ["claude", "codex"]

    @MainActor final class Backend: ChatBackend {
        let events: AsyncStream<ChatEvent>
        let sink: AsyncStream<ChatEvent>.Continuation
        let session: String?
        var sessionId: String? { session }
        var sent: [String] = []
        var ids: [String?] = []
        var onStart: [ChatEvent] = []
        init(session: String? = nil, onStart: [ChatEvent] = []) {
            (events, sink) = AsyncStream.makeStream()
            self.session = session
            self.onStart = onStart
        }
        func start() async throws {
            for event in onStart { sink.yield(event) }
            onStart = []
        }
        func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
            sent.append(text)
            ids.append(queued ?? id)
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
        func close() async { sink.finish() }
    }

    /// A records folder of the test's own, and a clock that runs only when told.
    @MainActor final class Rig {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kam-\(UUID().uuidString.prefix(8))")
        var due: [@MainActor () -> Void] = []
        let schedule = Chat.arsenalSchedule
        init() {
            ArsenalRecords.root.value = root
            Chat.arsenalSchedule = { [unowned self] _, work in due.append(work) }
        }
        /// Runs what the clock has due (a wake's window passed).
        func tick() {
            let work = due
            due = []
            work.forEach { $0() }
        }
        func finish() {
            ArsenalRecords.root.value = nil
            Chat.arsenalSchedule = schedule
            StorylineSeams.backend = nil
            try? FileManager.default.removeItem(at: root)
        }
    }

    func provider(_ cli: String) throws -> ProviderDescriptor { try #require(Registry.provider(cli)) }

    /// A chat on `backend`, started, its session known.
    func chat(_ cli: String, _ backend: Backend, resume: String? = nil) async throws -> Chat {
        StorylineSeams.backend = { _, _ in backend }
        let summary = resume.map { SessionSummary(id: $0, agent: cli == "codex" ? .codex : .claude, title: "Past", updated: .now) }
        let chat = Chat(provider: try provider(cli), folder: Self.folder, resume: summary)
        // A chat that takes its reports (its Arsenal on); one that can't: their own tests.
        chat.takesReports = nil
        await chat.start()
        await settle()
        return chat
    }

    func settle() async { for _ in 0..<200 { await Task.yield() } }

    func until(_ check: () -> Bool) async -> Bool {
        for _ in 0..<5000 where !check() { await Task.yield() }
        return check()
    }

    static let lead = MessageSender(kind: .chat, key: "lead-session", name: "Kore-main", short: "10ea5a9b")

    static func report(_ name: String, _ outcome: MessageSender.Outcome = .endedTurn, last: String? = "Timers are back on mybox.") -> MessageSender {
        MessageSender(kind: .report, key: name.lowercased(), name: name, short: "ebf51ea0", outcome: outcome, last: last)
    }

    // MARK: Words

    @Test(arguments: [
        ("From Kore-main: Restore now.", "Restore now."),
        ("from kore-main:  Restore now.", "Restore now."),
        ("From \u{201C}Kore-main\u{201D}: Restore now.", "Restore now."),
        ("From \"KORE-MAIN\": Restore now.", "Restore now."),
        ("From Kore-mainly: Restore now.", "From Kore-mainly: Restore now."),
        ("Restore now. From Kore-main: x", "Restore now. From Kore-main: x"),
        ("From Kore-main:", "From Kore-main:"),
    ])
    func aSendersLeadIsLeftOutOfTheBox(text: String, shown: String) {
        #expect(MessageSender.shownText(text, sender: Self.lead) == shown)
        // The owner's own message, and Kore's, keep every word.
        #expect(MessageSender.shownText(text, sender: nil) == text)
    }

    @Test(arguments: MessageSender.Outcome.allCases)
    func aReportSaysHowTheWorkEnded(outcome: MessageSender.Outcome) {
        let line = MessageSender.reportLine(title: "Chats", short: "ebf51ea0", outcome: outcome, last: "Timers are back.")
        #expect(line == "From Kore: \u{201C}Chats\u{201D} (ebf51ea0) \(outcome.rawValue) · \u{201C}Timers are back.\u{201D} · kore_read_chat ebf51ea0")
        #expect(MessageSender.reportLine(title: "Chats", short: "ebf51ea0", outcome: outcome, last: nil)
            == "From Kore: \u{201C}Chats\u{201D} (ebf51ea0) \(outcome.rawValue) · kore_read_chat ebf51ea0")
        #expect(MessageSender.report(in: line)?.outcome == outcome)
    }

    /// The chip keeps the whole line (its hover shows it); the CLI reads it cut to 80.
    @Test func aLastLineIsOneTrimmedLineTheCLIReadsCutToEighty() throws {
        #expect(MessageSender.lastLine(of: "First.\n\n  Timers are back on mybox.  \n\n") == "Timers are back on mybox.")
        let long = try #require(MessageSender.lastLine(of: String(repeating: "a", count: 200)))
        #expect(long.count == 200)
        let item = MessageSender.reportItem(title: "Chats", short: "ebf51ea0", outcome: .endedTurn, last: long)
        let said = try #require(KoreReportWords.parse(item)?.last)
        #expect(said.count == 80 && said.hasSuffix("\u{2026}"))
        #expect(MessageSender.lastLine(of: String(repeating: "b", count: 900))?.count == MessageSender.lastKept)
        #expect(MessageSender.lastLine(of: " \n ") == nil && MessageSender.lastLine(of: nil) == nil)
        #expect(MessageSender.cut("Allow git push\nto origin?") == "Allow git push to origin?")
    }

    /// A card's title, a CLI's exit, or nothing: what the report's last line is.
    @Test(arguments: clis)
    func aReportsLastLineForACardAnEndAndNothing(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = Backend(session: "b-\(cli)")
        let b = try await chat(cli, backend)
        #expect(b.arsenalReportLast(.exited(status: 1), .cliEnded) == "\(b.provider.name) exited (code 1)")
        #expect(b.arsenalReportLast(.exited(status: 0), .cliEnded) == nil)
        #expect(b.arsenalReportLast(.turnFinished("t1", .completed, duration: nil), .endedTurn) == nil)
        let card = Approval(id: "r1", title: "Allow git push to origin/next?", detail: nil, body: "git push", canAlwaysAllow: false, questions: [])
        #expect(b.arsenalReportLast(.approvalRequested(card), .waitingOnCard) == nil)
        b.approvals.apply(.approvalRequested(card))
        #expect(b.arsenalReportLast(.approvalRequested(card), .waitingOnCard) == "Allow git push to origin/next?")
    }

    @Test func aWakeCarriesEveryReportInKoresWords() throws {
        let reports = [Self.report("Chats"), Self.report("Kore-3", .stopped, last: nil)]
        let text = MessageSender.wakeText(reports)
        #expect(text.hasPrefix("From Kore: reports\n\u{201C}Chats\u{201D} (ebf51ea0) ended its turn"))
        let read = try #require(MessageSender.report(in: text))
        #expect(read.kind == .report && read.chips.map(\.name) == ["Chats", "Kore-3"] && read.chips.map(\.outcome) == [.endedTurn, .stopped])
        #expect(KoreReportWords.isKore(text) && !KoreReportWords.isKore("From Kore: hello") && !KoreReportWords.isKore("Timers are back"))
    }

    /// A sender on another device shows it: the Mac's chat seen from a box chat, a box's from the
    /// Mac or from another box; one on the same device is plain.
    @Test func aSenderElsewhereIsSeenWithItsDevice() {
        let mac = MessageSender(kind: .chat, key: "k", name: "Kore-main", short: "10ea5a9b")
        let box = MessageSender(kind: .report, key: "d", name: "Deploy", short: "c4f04bcf", outcome: .endedTurn, device: "mybox")
        #expect(mac.place(seenFrom: nil) == .same && mac.place(seenFrom: "mybox") == .mac)
        #expect(box.place(seenFrom: "mybox") == .same && box.place(seenFrom: nil) == .box("mybox") && box.place(seenFrom: "other") == .box("mybox"))
        // Kept with the record and carried on the wire.
        let back = try? JSONDecoder().decode(MessageSender.self, from: JSONEncoder().encode(box))
        #expect(back?.device == "mybox")
    }

    // MARK: The record

    @Test func theRecordRoundTripsPrivateAndBounded() throws {
        let rig = Rig()
        defer { rig.finish() }
        var record = ArsenalRecord()
        for i in 0..<(ArsenalRecord.limit + 20) { record.add(Self.lead, id: "m\(i)", text: "message \(i)") }
        record.reportTo = "lead-session"
        record.pending = [Self.report("Chats")]
        record.delivered([Self.report("Design")], anchor: "m519", turn: "t9")
        #expect(record.messages.count == ArsenalRecord.limit && record.sender(for: "m0") == nil && record.sender(for: "m519") == Self.lead)
        ArsenalRecords.write(record, key: "session/1")
        let url = try #require(ArsenalRecords.url("session/1"))
        #expect(url.lastPathComponent == "session_1.json")
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        let back = try #require(ArsenalRecords.read("session/1"))
        #expect(back == record)
        ArsenalRecords.write(ArsenalRecord(), key: "session/1")
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func textBindsTheEarliestUnboundInItsWindowOnly() {
        var record = ArsenalRecord()
        let now = Date()
        record.add(MessageSender(kind: .chat, key: "a", name: "A", short: "a", at: now.addingTimeInterval(-60)), id: "k1", text: "go")
        record.add(MessageSender(kind: .chat, key: "b", name: "B", short: "b", at: now.addingTimeInterval(-30)), id: "k2", text: "go")
        // Two the same: the earliest first, then the other; none left, none.
        #expect(record.bind(id: "c1", text: "go", at: now).sender?.name == "A")
        #expect(record.bind(id: "c2", text: "go", at: now).sender?.name == "B")
        #expect(record.bind(id: "c3", text: "go", at: now).sender == nil)
        #expect(record.sender(for: "c1")?.name == "A" && record.sender(for: "c2")?.name == "B")
        // Outside the window: no tag.
        var old = ArsenalRecord()
        old.add(MessageSender(kind: .chat, key: "a", name: "A", short: "a", at: now.addingTimeInterval(-ArsenalRecord.textWindow - 5)), id: "k", text: "go")
        #expect(old.bind(id: "c", text: "go", at: now).sender == nil)
        #expect(old.bind(id: "c", text: "other", at: nil).sender == nil)
    }

    /// Live, a message comes back under a box's own id: bound by its text, once. One already shown
    /// under its own id never takes the owner's same words typed after it.
    @Test func liveTextBindsOnlyAMessageNotYetShown() {
        // Sent now: `Self.lead` is as old as the run's first read of it (a Mac asleep mid-run
        // puts that past `textWindow`).
        var lead = Self.lead
        lead.at = Date()
        var record = ArsenalRecord()
        record.add(lead, id: "kore-1", text: "restore mybox")
        // A box's chat: its id for it isn't Kore's.
        #expect(record.bind(id: "box-1", text: "restore mybox", at: Date()).sender == lead)
        #expect(record.bind(id: "box-2", text: "restore mybox", at: Date()).sender == nil)
        // A chat here: shown under Kore's id, then the owner types the same.
        record.add(Self.lead, id: "kore-2", text: "check it")
        #expect(record.bind(id: "kore-2", text: "check it", at: Date()).sender == Self.lead)
        #expect(record.bind(id: "owner-1", text: "check it", at: Date()).sender == nil)
        // Read back later under the CLI's own id, it still binds.
        #expect(record.bind(id: "cli-2", text: "check it", at: nil).sender == Self.lead)
    }

    @Test func aForksRecordTakesTheNewSessionsIdsByPlaceAndText() {
        var record = ArsenalRecord()
        record.add(Self.lead, id: "old-1", text: "first")
        record.add(MessageSender.wake([Self.report("Chats")]), id: "old-2", text: "wake")
        record.add(Self.lead, id: "old-3", text: "first")
        record.delivered([Self.report("Design")], anchor: "old-2")
        record.pending = [Self.report("Kore-3")]
        let mapped = record.remapped(onto: [("new-1", "first"), ("own", "mine"), ("new-2", "wake"), ("new-3", "first")])
        #expect(mapped.sender(for: "new-1") == Self.lead && mapped.sender(for: "new-2")?.chips.first?.name == "Chats" && mapped.sender(for: "new-3") == Self.lead)
        #expect(mapped.sender(for: "own") == nil && mapped.sender(for: "old-1") == nil)
        #expect(mapped.chips.map(\.anchor) == ["new-2"] && mapped.pending.isEmpty)
        // A copy only to the first message: what has no place left out.
        #expect(record.remapped(onto: [("c-1", "first")]).messages.count == 1)
    }

    @Test func aRollbackDropsWhatItCutAndALoadWhatTheHistoryLost() {
        var record = ArsenalRecord()
        record.add(Self.lead, id: "k1", text: "one")
        record.add(Self.lead, id: "k2", text: "two")
        record.alias("turn-2", for: "k2")
        record.delivered([Self.report("Chats")], anchor: "k2")
        record.delivered([Self.report("Codex")], anchor: nil, turn: "turn-9")
        var cut = record
        cut.drop(["k2"])
        #expect(cut.messages.map(\.ids) == [["k1"]] && cut.chips.map(\.report.name) == ["Codex"])
        var pruned = record
        pruned.prune(keeping: ["turn-2", "turn-9"])
        #expect(pruned.messages.map(\.ids) == [["k2", "turn-2"]] && pruned.chips.count == 1 && pruned.chips[0].report.name == "Codex")
        // Only the history's last pages read in (a compaction's, a long chat's): what's before
        // the oldest message they hold stays; what's after it and missing goes.
        var tail = record
        tail.prune(tail: ["turn-2"])
        #expect(tail.messages.count == 2 && tail.chips.count == 2)
        tail.prune(tail: ["k1"])
        #expect(tail.messages.map(\.ids) == [["k1"]] && tail.chips.map(\.report.name) == ["Codex"])
    }

    // MARK: A message from another chat

    /// Its text goes to the CLI and stays the entry's whole; only the box leaves the lead out;
    /// no notice row says who sent it.
    @Test(arguments: clis)
    func anothersMessageKeepsItsTextWithItsSender(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = Backend(session: "s-\(cli)")
        let b = try await chat(cli, backend)
        let text = "From Kore-main: Restore now: put mybox's timers back."
        #expect((try? b.arsenalSend(text, from: "“Kore-main” · 10ea5a9b", sender: Self.lead).get()) == "Sent.")
        #expect(await until { backend.sent == [text] })
        let entry = try #require(b.transcriptView.entries.last { $0.kind == .user })
        #expect(entry.text == text && entry.sender == Self.lead && entry.sentBy == .chat)
        #expect(MessageSender.shownText(entry.text, sender: entry.sender) == "Restore now: put mybox's timers back.")
        #expect(!b.transcriptView.entries.contains { $0.kind == .notice && $0.text.hasPrefix("Arsenal · sent by") })
        // Without a sender (a box chat to one on the same box): its notice row, as before.
        _ = b.arsenalSend("again", from: "“Box lead” · 12345678")
        #expect(b.transcriptView.entries.contains { $0.kind == .notice && $0.text == "Arsenal · sent by “Box lead” · 12345678" })
    }

    /// A relaunch reads the chat's history again under its CLI's ids: Claude keeps Kore's, a
    /// Codex turn's first message reads back as the turn's id; a message taken into a running
    /// turn reads back under one Kore never saw, and is found by its text.
    @Test(arguments: clis)
    func theSenderBindsToTheCLIsIdAfterAReload(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let session = "s-\(cli)"
        let live = Backend(session: session)
        let b = try await chat(cli, live)
        live.sink.yield(.sessionIdentified(session))
        _ = b.arsenalSend("build it", from: "x", sender: Self.lead)
        #expect(await until { live.sent == ["build it"] })
        let sentID = try #require(live.ids.first ?? nil)
        live.sink.yield(.turnStarted("turn-1", origin: .user, at: .now))
        live.sink.yield(.turnFinished("turn-1", .completed, duration: nil))
        #expect(await until { b.arsenalRecord.sender(for: "turn-1") != nil })
        // Sent while a turn ran.
        live.sink.yield(.turnStarted("turn-2", origin: .user, at: .now))
        #expect(await until { b.status.isRunning })
        _ = b.arsenalSend("and test it", from: "x", sender: Self.lead)
        #expect(await until { live.sent.count == 2 })

        let first = cli == "codex" ? "turn-1" : sentID
        let history: [ChatEvent] = [
            .userMessage(text: "mine", attachments: [], id: "owner-1"),
            .userMessage(text: "build it", attachments: [], id: first),
            .turnStarted("turn-2", origin: .user, at: .now),
            .messageQueued(id: "cli-own-id", text: "and test it", attachments: []),
            .queuedMessage(id: "cli-own-id", .inTurn(after: nil)),
            .turnFinished("turn-2", .completed, duration: nil),
        ]
        let reopened = try await chat(cli, Backend(session: session, onStart: [.replayed(history)]), resume: session)
        #expect(await until { reopened.transcriptView.entries.count { $0.kind == .user } == 3 })
        let users = reopened.transcriptView.entries.filter { $0.kind == .user }
        #expect(users.map(\.sentBy) == [.owner, .chat, .chat], "\(users.map(\.text))")
        #expect(reopened.arsenalRecord.sender(for: "cli-own-id") == Self.lead)
    }

    /// A compaction: Claude's history before it in an earlier page, or a new session after it:
    /// the messages on both sides keep their senders.
    @Test(arguments: clis)
    func sendersHoldAcrossACompaction(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        var record = ArsenalRecord()
        record.add(Self.lead, id: "before", text: "old ask")
        record.add(MessageSender.wake([Self.report("Chats")]), id: "after", text: MessageSender.wakeText([Self.report("Chats")]))
        ArsenalRecords.write(record, key: "s1")
        let after: [ChatEvent] = [
            .compacted(at: .now), .userMessage(text: MessageSender.wakeText([Self.report("Chats")]), attachments: [], id: "after"),
        ]
        let backend = Backend(session: "s1", onStart: [.replayed(after), .sessionIdentified("s2")])
        let chat = try await chat(cli, backend, resume: "s1")
        #expect(await until { chat.transcriptView.entries.contains { $0.kind == .user } })
        #expect(chat.transcriptView.entries.first { $0.kind == .user }?.sentBy == .kore)
        // The page before it, read in later.
        chat.transcriptView.prepend([.userMessage(text: "old ask", attachments: [], id: "before")], more: false)
        #expect(chat.transcriptView.entries.first { $0.kind == .user }?.sender == Self.lead)
        // Under the new session too.
        #expect(await until { ArsenalRecords.read("s2")?.sender(for: "before") == Self.lead })
        #expect(ArsenalRecords.read("s2")?.sender(for: "after")?.chips.count == 1)
    }

    // MARK: Reports

    /// While the chat works a report waits: no message. A tool's result takes it, once: a chip
    /// in its transcript from then on, kept with its place.
    @Test(arguments: clis)
    func aBusyChatsReportWaitsForItsNextToolResult(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = Backend(session: "a-\(cli)")
        let a = try await chat(cli, backend)
        backend.sink.yield(.sessionIdentified("a-\(cli)"))
        a.draft = "work on it"
        a.send()
        #expect(await until { backend.sent == ["work on it"] })
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        #expect(await until { a.status.isRunning })
        a.arsenalQueueReport(Self.report("Chats"))
        rig.tick()
        await settle()
        #expect(backend.sent == ["work on it"] && a.pendingReports.count == 1)
        let taken = a.arsenalTakeReports()
        #expect(taken.map(\.name) == ["Chats"] && a.pendingReports.isEmpty && a.arsenalTakeReports().isEmpty)
        let chips = a.transcriptView.entries.filter(\.isReportRow)
        #expect(chips.count == 1 && chips[0].kind == .notice && chips[0].sender?.outcome == .endedTurn)
        #expect(ArsenalRecords.read("a-\(cli)")?.chips.map(\.report.name) == ["Chats"])
        // Its turn ends with nothing waiting: no wake.
        backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
        await settle()
        rig.tick()
        await settle()
        #expect(backend.sent == ["work on it"])
    }

    /// Idle: reports that come together share one wake; Kore's message shows only as chips.
    @Test(arguments: clis)
    func anIdleChatIsWokenOnceForSeveral(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = Backend(session: "a-\(cli)")
        let a = try await chat(cli, backend)
        a.arsenalQueueReport(Self.report("Chats"))
        a.arsenalQueueReport(Self.report("Design", .waitingOnCard, last: "Allow git push?"))
        #expect(rig.due.count == 1)
        rig.tick()
        #expect(await until { backend.sent.count == 1 })
        #expect(backend.sent == [MessageSender.wakeText([Self.report("Chats"), Self.report("Design", .waitingOnCard, last: "Allow git push?")])])
        let wake = try #require(a.transcriptView.entries.last { $0.kind == .user })
        #expect(wake.sentBy == .kore && wake.sender?.chips.map(\.name) == ["Chats", "Design"] && a.pendingReports.isEmpty)
        #expect(a.status.title(fallback: "New chat") == "New chat", "a wake never titles the chat")
    }

    /// Busy when it came, idle after with it still waiting: one wake then.
    @Test(arguments: clis)
    func aBusyChatIsWokenOnceItsTurnEnds(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = Backend(session: "a-\(cli)")
        let a = try await chat(cli, backend)
        a.draft = "work"
        a.send()
        #expect(await until { backend.sent.count == 1 })
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        #expect(await until { a.status.isRunning })
        a.arsenalQueueReport(Self.report("Chats"))
        #expect(rig.due.isEmpty, "no wake while it works")
        backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
        #expect(await until { rig.due.count == 1 })
        rig.tick()
        #expect(await until { backend.sent.count == 2 })
        #expect(backend.sent.last == MessageSender.wakeText([Self.report("Chats")]))
        rig.tick()
        await settle()
        #expect(backend.sent.count == 2)
    }

    /// A report after a "restart": new chats, the same records; it reaches the chat it was for.
    @Test(arguments: clis)
    func aReportAfterARestartReachesItsSender(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let first = Backend(session: "b-\(cli)")
        let b = try await chat(cli, first)
        first.sink.yield(.sessionIdentified("b-\(cli)"))
        await settle()
        _ = b.arsenalSend("build it", from: "x", sender: Self.lead, reportTo: UUID())
        #expect(await until { ArsenalRecords.read("b-\(cli)")?.reportTo == "lead-session" })

        let backend = Backend(session: "b-\(cli)", onStart: [.replayed([])])
        let reopened = try await chat(cli, backend, resume: "b-\(cli)")
        let lead = try await chat(cli, Backend(session: "lead-session"), resume: "lead-session")
        let (send, find) = (Chat.arsenalReportSend, Chat.arsenalChat)
        defer { (Chat.arsenalReportSend, Chat.arsenalChat) = (send, find) }
        var heard: [(UUID, MessageSender)] = []
        Chat.arsenalChat = { $0 == lead.arsenalSenderKey ? lead : nil }
        Chat.arsenalReportSend = { to, _, report in heard.append((to, report)) }
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        backend.sink.yield(.toolStarted(ToolCall(id: "tool-t1", name: "Bash", detail: "make")))
        backend.sink.yield(.toolFinished(id: "tool-t1", output: "ok", isError: false))
        backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
        #expect(await until { heard.count == 1 })
        #expect(heard.first?.0 == lead.id && heard.first?.1.outcome == .endedTurn && heard.first?.1.name == Chat.senderName(reopened.title))
        #expect(ArsenalRecords.read("b-\(cli)")?.reportTo == nil)
    }

    /// After a restart, its record still names the last sender; a new message comes from it.
    /// A resumed Claude first answers a prompt of its own (its scan of tasks the last process
    /// left: a turn with nothing in it) before it takes the message: no report until the
    /// message's own turn ends, then one, with its last line.
    @Test(arguments: clis)
    func aRestoredSenderHearsNothingUntilTheNewMessagesTurnEnds(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        var record = ArsenalRecord()
        record.reportTo = "lead-session"
        ArsenalRecords.write(record, key: "b-\(cli)")
        let backend = Backend(session: "b-\(cli)", onStart: [.replayed([])])
        let b = try await chat(cli, backend, resume: "b-\(cli)")
        let lead = try await chat(cli, Backend(session: "lead-session"), resume: "lead-session")
        let (send, find) = (Chat.arsenalReportSend, Chat.arsenalChat)
        defer { (Chat.arsenalReportSend, Chat.arsenalChat) = (send, find) }
        var heard: [MessageSender] = []
        Chat.arsenalChat = { $0 == lead.arsenalSenderKey ? lead : nil }
        Chat.arsenalReportSend = { _, _, report in heard.append(report) }
        // The restored sender, before any message: a turn with nothing in it says nothing.
        backend.sink.yield(.turnStarted("scan-0", origin: .agentFinished, at: .now))
        backend.sink.yield(.turnFinished("scan-0", .completed, duration: nil))
        await settle()
        #expect(heard.isEmpty)
        _ = b.arsenalSend("From Kore-main: item C", from: "x", sender: Self.lead, reportTo: lead.id)
        // The turn Kore opened on the send ends first, answering the CLI's own prompt.
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
        await settle()
        #expect(heard.isEmpty, "\(heard.map(\.outcome))")
        #expect(b.arsenalReportTo == lead.id)
        // Then the message's own turn.
        backend.sink.yield(.turnStarted("t2", origin: .cli, at: .now))
        backend.sink.yield(.text("a2", .answer, "Working on C.\nC is done."))
        backend.sink.yield(.turnFinished("t2", .completed, duration: nil))
        #expect(await until { heard.count == 1 })
        #expect(heard.first?.outcome == .endedTurn && heard.first?.last == "C is done.")
    }

    // MARK: Who sent it, as the transcript's features ask

    /// Kore's messages and rows are in none of rail, ↑ recall, the pinned header, rollback,
    /// title or search; another chat's is a turn in the rail but not the owner's for recall or
    /// the header.
    @Test func reportsAndOrchestratorsMessagesAreLeftOutWhereTheyArentTheOwners() throws {
        let store = TranscriptStore()
        let wakeText = MessageSender.wakeText([Self.report("Chats")])
        let senders: [String: MessageSender] = ["orch": Self.lead]
        store.log.senderOf = { id, _, _ in id.flatMap { senders[$0] } }
        let events: [ChatEvent] = [
            .userMessage(text: "mine", attachments: [], id: "own"),
            .turnStarted("t1", origin: .user, at: .now), .turnFinished("t1", .completed, duration: nil),
            .userMessage(text: "From Kore-main: restore it", attachments: [], id: "orch"),
            .turnStarted("t2", origin: .user, at: .now), .turnFinished("t2", .completed, duration: nil),
            .userMessage(text: wakeText, attachments: [], id: "wake"),
            .turnStarted("t3", origin: .user, at: .now), .turnFinished("t3", .completed, duration: nil),
        ]
        store.apply(.replayed(events))
        store.log.reportChip(Self.report("Design"))
        store.drawNow()
        let users = store.entries.filter { $0.kind == .user }
        #expect(users.map(\.sentBy) == [.owner, .chat, .kore])
        // Rail: the owner's and the orchestrator's turns.
        #expect(store.messageCount == 2)
        // ↑ recall: the owner's only.
        #expect(store.sentMessages == ["mine"])
        // Pinned header: the owner's only.
        #expect(users.map(\.isOwners) == [true, false, false])
        // Rollback and fork: never to Kore's.
        let actions = store.sections.flatMap(\.items).compactMap { item -> (UUID, TranscriptStore.MessageActions)? in
            if case .message(let e, _, _) = item.row, let a = item.actions { (e.id, a) } else { nil }
        }
        #expect(actions.first { $0.0 == users[2].id } == nil)
        #expect(actions.first { $0.0 == users[1].id }?.1.canRollBack == true)
        // The wake starts no section (no new header): its whispers sit in the turn above, under
        // the orchestrator's message; the orchestrator's does start one.
        #expect(!store.sections.contains { $0.header?.id == users[2].id })
        #expect(store.sections.contains { $0.header?.id == users[1].id })
        let above = try #require(store.sections.last { $0.header?.id == users[1].id })
        #expect(above.items.contains { if case .entry(let e) = $0.row { e.id == users[2].id } else { false } })
        // Search: not in Kore's words.
        #expect(store.message(saying: "Timers are back") == nil)
        #expect(store.message(saying: "restore it") == users[1].id)
        // Title: never Kore's words.
        let status = ChatStatus(resume: nil)
        status.apply(.userMessage(text: wakeText, attachments: [], id: "w"))
        #expect(status.firstPrompt == nil)
        // The delivered chip: a row of Kore's on the timeline, its sender's glyph for a dot, never a message.
        #expect(store.entries.last?.isReportRow == true && TranscriptStore.dot(.entry(store.entries.last!)) == .sender(""))
        #expect(store.entries.last.flatMap { TimelineRow.whisper(.entry($0)) }?.name == "Design")
    }

    @Test(arguments: clis)
    func aRollbackToKoresMessageIsRefused(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = Backend(session: "a-\(cli)")
        let a = try await chat(cli, backend)
        a.arsenalQueueReport(Self.report("Chats"))
        rig.tick()
        #expect(await until { a.transcriptView.entries.contains { $0.sentBy == .kore } })
        let wake = try #require(a.transcriptView.entries.first { $0.sentBy == .kore })
        a.rollBack(wake)
        #expect(a.transcriptView.entries.contains { $0.id == wake.id })
    }

    // MARK: Held for a sender that can't take them (0.3.14)

    /// Its Arsenal off: the report waits with its tab's dot and wakes nothing; on again, it goes.
    @Test(arguments: clis)
    func aReportWaitsWhileItsArsenalIsOffThenGoes(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = Backend(session: "a-\(cli)")
        let a = try await chat(cli, backend)
        backend.sink.yield(.sessionIdentified("a-\(cli)"))
        await settle()
        a.takesReports = { [weak a] in a?.arsenal != nil }
        a.arsenalQueueReport(Self.report("Chats"))
        rig.tick()
        await settle()
        #expect(a.arsenalReportsHeld && backend.sent.isEmpty && a.pendingReports.count == 1)
        #expect(ArsenalRecords.read("a-\(cli)")?.pending.map(\.name) == ["Chats"])
        a.arsenal = .drive
        #expect(await until { !rig.due.isEmpty })
        rig.tick()
        #expect(await until { backend.sent.count == 1 })
        #expect(!a.arsenalReportsHeld && a.pendingReports.isEmpty && backend.sent.first?.contains("Chats") == true)
    }

    /// Closed when its report is due: kept in its record (by its key) and given when it's open
    /// again; one kept a day or more goes nowhere.
    @Test(arguments: clis)
    func aClosedSendersReportWaitsForItToOpenADayAtMost(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let first = Backend(session: "b-\(cli)")
        let b = try await chat(cli, first)
        first.sink.yield(.sessionIdentified("b-\(cli)"))
        await settle()
        _ = b.arsenalSend("build it", from: "x", sender: Self.lead, reportTo: UUID())
        let (send, find, hold) = (Chat.arsenalReportSend, Chat.arsenalChat, Chat.arsenalReportHold)
        defer { (Chat.arsenalReportSend, Chat.arsenalChat, Chat.arsenalReportHold) = (send, find, hold) }
        // The sender closed: its key names no open chat, the id it sent from none either.
        Chat.arsenalChat = { _ in nil }
        Chat.arsenalReportSend = { _, from, report in
            if let key = from.arsenalReportKey { Chat.arsenalReportHold?(key, report) }
        }
        var held: [(String, MessageSender)] = []
        Chat.arsenalReportHold = { key, report in held.append((key, report)) }
        first.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        first.sink.yield(.text("a1", .answer, "Built."))
        first.sink.yield(.turnFinished("t1", .completed, duration: nil))
        #expect(await until { held.count == 1 })
        #expect(held.first?.0 == "lead-session" && held.first?.1.outcome == .endedTurn)

        // Kept for it, as Kore keeps it: given once it's open again.
        Chat.arsenalHoldReport(Self.report("Chats"), recordKey: "lead-\(cli)")
        let backend = Backend(session: "lead-\(cli)", onStart: [.replayed([])])
        let lead = try await chat(cli, backend, resume: "lead-\(cli)")
        #expect(lead.pendingReports.count == 1)
        rig.tick()
        #expect(await until { backend.sent.count == 1 })
        #expect(lead.pendingReports.isEmpty)

        // A day on: dropped, nothing woken.
        var stale = Self.report("Design")
        stale.at = Date().addingTimeInterval(-Chat.arsenalReportKeep - 60)
        Chat.arsenalHoldReport(stale, recordKey: "late-\(cli)")
        let late = Backend(session: "late-\(cli)", onStart: [.replayed([])])
        let opened = try await chat(cli, late, resume: "late-\(cli)")
        rig.tick()
        await settle()
        #expect(late.sent.isEmpty && opened.pendingReports.isEmpty && !opened.arsenalReportsHeld)
    }
}
