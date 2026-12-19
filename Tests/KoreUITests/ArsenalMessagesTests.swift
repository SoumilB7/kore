import Foundation
import KoreCore
@testable import src
import Testing

@testable import KoreUI

extension HostOverrideTests {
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

    @MainActor final class Rig {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kam-\(UUID().uuidString.prefix(8))")
        var due: [@MainActor () -> Void] = []
        let schedule = Chat.arsenalSchedule
        init() {
            ArsenalRecords.root.value = root
            Chat.arsenalSchedule = { [unowned self] _, work in due.append(work) }
        }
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

    func chat(_ cli: String, _ backend: Backend, resume: String? = nil) async throws -> Chat {
        StorylineSeams.backend = { _, _ in backend }
        let summary = resume.map { SessionSummary(id: $0, agent: cli == "codex" ? .codex : .claude, title: "Past", updated: .now) }
        let chat = Chat(provider: try provider(cli), folder: Self.folder, resume: summary)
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

    @Test func aSenderElsewhereIsSeenWithItsDevice() {
        let mac = MessageSender(kind: .chat, key: "k", name: "Kore-main", short: "10ea5a9b")
        let box = MessageSender(kind: .report, key: "d", name: "Deploy", short: "c4f04bcf", outcome: .endedTurn, device: "mybox")
        #expect(mac.place(seenFrom: nil) == .same && mac.place(seenFrom: "mybox") == .mac)
        #expect(box.place(seenFrom: "mybox") == .same && box.place(seenFrom: nil) == .box("mybox") && box.place(seenFrom: "other") == .box("mybox"))
        let back = try? JSONDecoder().decode(MessageSender.self, from: JSONEncoder().encode(box))
        #expect(back?.device == "mybox")
    }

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
        #expect(record.bind(id: "c1", text: "go", at: now).sender?.name == "A")
        #expect(record.bind(id: "c2", text: "go", at: now).sender?.name == "B")
        #expect(record.bind(id: "c3", text: "go", at: now).sender == nil)
        #expect(record.sender(for: "c1")?.name == "A" && record.sender(for: "c2")?.name == "B")
        var old = ArsenalRecord()
        old.add(MessageSender(kind: .chat, key: "a", name: "A", short: "a", at: now.addingTimeInterval(-ArsenalRecord.textWindow - 5)), id: "k", text: "go")
        #expect(old.bind(id: "c", text: "go", at: now).sender == nil)
        #expect(old.bind(id: "c", text: "other", at: nil).sender == nil)
    }

    @Test func liveTextBindsOnlyAMessageNotYetShown() {
        var lead = Self.lead
        lead.at = Date()
        var record = ArsenalRecord()
        record.add(lead, id: "kore-1", text: "restore mybox")
        #expect(record.bind(id: "box-1", text: "restore mybox", at: Date()).sender == lead)
        #expect(record.bind(id: "box-2", text: "restore mybox", at: Date()).sender == nil)
        record.add(Self.lead, id: "kore-2", text: "check it")
        #expect(record.bind(id: "kore-2", text: "check it", at: Date()).sender == Self.lead)
        #expect(record.bind(id: "owner-1", text: "check it", at: Date()).sender == nil)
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
        var tail = record
        tail.prune(tail: ["turn-2"])
        #expect(tail.messages.count == 2 && tail.chips.count == 2)
        tail.prune(tail: ["k1"])
        #expect(tail.messages.map(\.ids) == [["k1"]] && tail.chips.map(\.report.name) == ["Codex"])
    }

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
        _ = b.arsenalSend("again", from: "“Box lead” · 12345678")
        #expect(b.transcriptView.entries.contains { $0.kind == .notice && $0.text == "Arsenal · sent by “Box lead” · 12345678" })
    }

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
        chat.transcriptView.prepend([.userMessage(text: "old ask", attachments: [], id: "before")], more: false)
        #expect(chat.transcriptView.entries.first { $0.kind == .user }?.sender == Self.lead)
        #expect(await until { ArsenalRecords.read("s2")?.sender(for: "before") == Self.lead })
        #expect(ArsenalRecords.read("s2")?.sender(for: "after")?.chips.count == 1)
    }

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
        backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
        await settle()
        rig.tick()
        await settle()
        #expect(backend.sent == ["work on it"])
    }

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

    @Test(arguments: clis)
    func aTurnCutByAClosedWindowContinuesAsItsSenderAndStillReportsBack(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let first = Backend(session: "b-\(cli)")
        let b = try await chat(cli, first)
        first.sink.yield(.sessionIdentified("b-\(cli)"))
        await settle()
        _ = b.arsenalSend("build it", from: "x", sender: Self.lead, reportTo: UUID())
        #expect(await until { first.ids.count == 1 })
        let sentId = try #require(first.ids.last ?? nil)
        #expect(await until { ArsenalRecords.read("b-\(cli)")?.reportTo == "lead-session" })

        let backend = Backend(session: "b-\(cli)", onStart: [.replayed([
            .userMessage(text: "build it", attachments: [], id: sentId),
            .turnStarted("t0", origin: .user, at: .now),
            .turnFinished("t0", .interrupted, duration: nil),
        ])])
        let reopened = try await chat(cli, backend, resume: "b-\(cli)")
        let lead = try await chat(cli, Backend(session: "lead-session"), resume: "lead-session")
        let (send, find) = (Chat.arsenalReportSend, Chat.arsenalChat)
        defer { (Chat.arsenalReportSend, Chat.arsenalChat) = (send, find) }
        var heard: [(UUID, MessageSender)] = []
        Chat.arsenalChat = { $0 == lead.arsenalSenderKey ? lead : nil }
        Chat.arsenalReportSend = { to, _, report in heard.append((to, report)) }
        #expect(reopened.continuesFor?.key == "lead-session")
        #expect(reopened.continuesMessage?.sender.key == "lead-session" && reopened.continuesMessage?.ids.contains(sentId) == true)

        #expect(reopened.sendContinuing(Workspace.resumeText(agents: 0, commands: 0)))
        #expect(await until { backend.ids.count == 1 })
        let continued = try #require(backend.ids.last ?? nil)
        #expect(ArsenalRecords.read("b-\(cli)")?.sender(for: continued)?.key == "lead-session")
        #expect(ArsenalRecords.read("b-\(cli)")?.reportTo == "lead-session")
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        backend.sink.yield(.text("a1", .answer, "Built."))
        backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
        #expect(await until { heard.count == 1 })
        #expect(heard.first?.0 == lead.id && heard.first?.1.outcome == .endedTurn && heard.first?.1.last == "Built.")
    }

    @Test(arguments: clis)
    func aTurnTheOwnerStartedContinuesAsTheOwner(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = Backend(session: "o-\(cli)", onStart: [.replayed([
            .userMessage(text: "fix it", attachments: [], id: "o1"),
            .turnStarted("t0", origin: .user, at: .now),
            .turnFinished("t0", .interrupted, duration: nil),
        ])])
        let chat = try await chat(cli, backend, resume: "o-\(cli)")
        #expect(chat.continuesFor == nil)
        #expect(chat.sendContinuing("Continue"))
        #expect(await until { backend.ids.count == 1 })
        let sent = try #require(backend.ids.last ?? nil)
        #expect(ArsenalRecords.read("o-\(cli)")?.sender(for: sent) == nil)
    }

    // A resumed claude first answers a prompt of its own (scan of leftover tasks) before the queued message.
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
        backend.sink.yield(.turnStarted("scan-0", origin: .agentFinished, at: .now))
        backend.sink.yield(.turnFinished("scan-0", .completed, duration: nil))
        await settle()
        #expect(heard.isEmpty)
        _ = b.arsenalSend("From Kore-main: item C", from: "x", sender: Self.lead, reportTo: lead.id)
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
        await settle()
        #expect(heard.isEmpty, "\(heard.map(\.outcome))")
        #expect(b.arsenalReportTo == lead.id)
        backend.sink.yield(.turnStarted("t2", origin: .cli, at: .now))
        backend.sink.yield(.text("a2", .answer, "Working on C.\nC is done."))
        backend.sink.yield(.turnFinished("t2", .completed, duration: nil))
        #expect(await until { heard.count == 1 })
        #expect(heard.first?.outcome == .endedTurn && heard.first?.last == "C is done.")
    }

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
        #expect(store.messageCount == 2)
        #expect(store.sentMessages == ["mine"])
        #expect(users.map(\.isOwners) == [true, false, false])
        let actions = store.sections.flatMap(\.items).compactMap { item -> (UUID, TranscriptStore.MessageActions)? in
            if case .message(let e, _, _) = item.row, let a = item.actions { (e.id, a) } else { nil }
        }
        #expect(actions.first { $0.0 == users[2].id } == nil)
        #expect(actions.first { $0.0 == users[1].id }?.1.canRollBack == true)
        #expect(!store.sections.contains { $0.header?.id == users[2].id })
        #expect(store.sections.contains { $0.header?.id == users[1].id })
        let above = try #require(store.sections.last { $0.header?.id == users[1].id })
        #expect(above.items.contains { if case .entry(let e) = $0.row { e.id == users[2].id } else { false } })
        #expect(store.message(saying: "Timers are back") == nil)
        #expect(store.message(saying: "restore it") == users[1].id)
        let status = ChatStatus(resume: nil)
        status.apply(.userMessage(text: wakeText, attachments: [], id: "w"))
        #expect(status.firstPrompt == nil)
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

        Chat.arsenalHoldReport(Self.report("Chats"), recordKey: "lead-\(cli)")
        let backend = Backend(session: "lead-\(cli)", onStart: [.replayed([])])
        let lead = try await chat(cli, backend, resume: "lead-\(cli)")
        #expect(lead.pendingReports.count == 1)
        rig.tick()
        #expect(await until { backend.sent.count == 1 })
        #expect(lead.pendingReports.isEmpty)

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
}

typealias ArsenalMessagesTests = HostOverrideTests.ArsenalMessagesTests
