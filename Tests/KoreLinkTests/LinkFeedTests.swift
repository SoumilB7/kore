import Foundation
import KoreCore
@testable import LinkProtocol
@testable import src
import Synchronization
import Testing

@testable import KoreLink
@testable import KoreUI

@MainActor
final class CountingSource: LinkFeedSource {
    var all: [String: Chat] = [:]
    var windowsList: [LinkWindow] = []
    private(set) var metaReads = 0
    private(set) var windowReads = 0

    func chats() -> [String: Chat] { all }
    func windows(view: LinkFeed.View) -> [LinkWindow] {
        windowReads += 1
        return windowsList
    }
    var unobserved: [String: String] = [:]

    func meta(_ chat: Chat, view: LinkFeed.View) -> ChatMeta {
        metaReads += 1
        var made = LinkSnapshot.meta(chat, view: view)
        if let title = unobserved[chat.id.uuidString] { made.title = title }
        return made
    }
    var extrasMade = LinkExtras(mac: nil, clis: nil)
    func extras(_ chats: [Chat]) -> LinkExtras { extrasMade }

    func add(_ provider: String = "claude") throws -> Chat {
        let chat = Chat(provider: try #require(Registry.provider(provider)), folder: URL(fileURLWithPath: "/tmp/korefeed-tests"))
        all[chat.id.uuidString] = chat
        return chat
    }
}

final class KeptClient: Sendable {
    let queue = DispatchQueue(label: "test.sink")
    private let kept = Mutex<[LinkMessage]>([])
    private let threads = Mutex<[Bool]>([])

    var messages: [LinkMessage] { queue.sync {}; return kept.withLock { $0 } }
    var types: [String] { messages.map(\.type) }
    var onMain: [Bool] { queue.sync {}; return threads.withLock { $0 } }

    @MainActor
    func make(full: Bool = false, phone: Bool = true, sweeps: Bool = false) -> LinkFeed.Client {
        let sink = LinkSink(queue: queue) { [self] data in
            if let message = try? LinkMessage.decode(data) { kept.withLock { $0.append(message) } }
        }
        sink.applied = { [self] main, _ in threads.withLock { $0.append(main) } }
        return LinkFeed.Client(sink: sink, full: full, phone: phone, sweeps: sweeps)
    }

    func clear() {
        queue.sync {}
        kept.withLock { $0 = [] }
    }
}

@MainActor
func watched(_ feed: LinkFeed) -> Feed<Int> {
    let scheduled = Feed<Int>()
    feed.onScheduled = { scheduled.send(1) }
    return scheduled
}

@MainActor
@Suite("link feed", .serialized, .timeLimit(.minutes(1)))
struct LinkFeedTests {
    @Test func oneReadFansOutToEveryClient() throws {
        let source = CountingSource()
        let feed = LinkFeed(source: source, taps: false)
        for _ in 0..<3 { _ = try source.add() }
        let a = KeptClient(), b = KeptClient()
        let ca = a.make(), cb = b.make()
        feed.attach(ca)
        feed.attach(cb)
        feed.tick()
        #expect(source.metaReads == 3 && source.windowReads == 1)
        #expect(a.types == ["snapshot"] && b.types == ["snapshot"])
        if case .snapshot(let rev, _, let chats, _)? = a.messages.first { #expect(rev == 1 && chats.count == 3) }
        feed.tick()
        #expect(source.metaReads == 3 && a.types == ["snapshot"] && !feed.due)
        #expect(a.onMain == [false, false] || a.onMain == [false])
        #expect(!b.onMain.contains(true))
        feed.detach(ca)
        feed.detach(cb)
    }

    @Test func onlyPhonesOnScreenCountForStayAwake() throws {
        let feed = LinkFeed(source: CountingSource(), taps: false)
        let a = KeptClient(), b = KeptClient(), c = KeptClient()
        let pa = a.make(), pb = b.make(), doorbell = c.make(phone: false, sweeps: true)
        feed.attach(pa)
        feed.attach(pb)
        feed.attach(doorbell)
        #expect(feed.phonesOnScreen == 2)
        feed.presence(pb, onScreen: false)
        #expect(feed.phonesOnScreen == 1)
        feed.presence(pa, onScreen: false)
        #expect(feed.phonesOnScreen == 0)
        feed.presence(pa, onScreen: true)
        feed.detach(pb)
        #expect(feed.phonesOnScreen == 1)
        feed.detach(pa)
        feed.detach(doorbell)
        #expect(feed.phonesOnScreen == 0)
    }

    @Test func aChatThatChangesIsReadAgainAloneAndSentAsADelta() async throws {
        let source = CountingSource()
        let feed = LinkFeed(source: source, taps: false)
        let chat = try source.add()
        _ = try source.add()
        let a = KeptClient()
        let client = a.make()
        feed.attach(client)
        feed.tick()
        let reads = source.metaReads
        let scheduled = watched(feed)
        chat.controls.mode = "plan"
        await scheduled.next()
        feed.tick()
        #expect(source.metaReads == reads + 1)
        #expect(a.types == ["snapshot", "delta"])
        if case .delta(_, _, let chats?, _, _, _)? = a.messages.last { #expect(chats.map(\.id) == [chat.id.uuidString]) }
        feed.detach(client)
    }

    @Test func aClientOffScreenGetsAttentionOnlyAndCatchesUpWhenBack() async throws {
        let source = CountingSource()
        let feed = LinkFeed(source: source, taps: false)
        let chat = try source.add()
        let a = KeptClient(), b = KeptClient()
        let ca = a.make(), cb = b.make()
        feed.attach(ca)
        feed.attach(cb)
        feed.tick()
        feed.presence(cb, onScreen: false)
        let scheduled = watched(feed)
        chat.controls.mode = "plan"
        await scheduled.next()
        feed.tick()
        #expect(a.types == ["snapshot", "delta"] && b.types == ["snapshot"])
        feed.noted(chat, .turnFinished("t1", .completed, duration: nil))
        #expect(a.types.last == "attn.event" && b.types.last == "attn.event")
        feed.presence(cb, onScreen: true)
        feed.tick()
        #expect(b.types == ["snapshot", "attn.event", "delta"])
        feed.detach(ca)
        feed.detach(cb)
    }

    @Test func nothingIsScheduledForTheSnapshotWhileNobodyLooks() async throws {
        let source = CountingSource()
        let feed = LinkFeed(source: source, taps: false)
        let chat = try source.add()
        let a = KeptClient()
        let client = a.make()
        feed.attach(client)
        feed.tick()
        feed.presence(client, onScreen: false)
        chat.controls.mode = "plan"
        await drainMain()
        #expect(!feed.due)
        feed.transcriptMarked()
        #expect(!feed.due)
        feed.noted(chat, .approvalRequested(Approval(id: "k", title: "Allow Bash?", detail: nil, body: "ls", canAlwaysAllow: false, questions: [])))
        #expect(feed.due)
        feed.detach(client)
    }

    @Test func theDoorbellsCompanionStillGetsAnUnobservedChangeWithinASecond() throws {
        let source = CountingSource()
        let feed = LinkFeed(source: source, taps: false)
        let chat = try source.add()
        let door = KeptClient(), phone = KeptClient()
        let doorClient = door.make(phone: false, sweeps: true), phoneClient = phone.make()
        feed.attach(doorClient)
        feed.attach(phoneClient)
        feed.tick()
        #expect(door.types == ["snapshot"] && phone.types == ["snapshot"])
        source.unobserved[chat.id.uuidString] = "elapsed 2m"
        for _ in 0..<3 { feed.sweepTick() }
        #expect(door.types == ["snapshot"])
        feed.sweepTick()
        #expect(door.types == ["snapshot", "delta"])
        if case .delta(_, _, let chats?, _, _, _)? = door.messages.last { #expect(chats.map(\.title) == ["elapsed 2m"]) }
        #expect(phone.types == ["snapshot"])
        feed.detach(doorClient)
        feed.detach(phoneClient)
    }

    @Test func aHeldClientGetsNothingUntilReleased() throws {
        let source = CountingSource()
        let feed = LinkFeed(source: source, taps: false)
        _ = try source.add()
        let a = KeptClient()
        let client = a.make()
        client.holding = true
        feed.attach(client)
        feed.tick()
        #expect(a.types.isEmpty)
        feed.release(client)
        feed.tick()
        #expect(a.types == ["snapshot"])
        feed.detach(client)
    }

    @Test func twoPhonesCostTheMainThreadWhatOneDoes() async throws {
        let source = CountingSource()
        var chats: [Chat] = []
        for i in 0..<40 { chats.append(try source.add(i % 2 == 0 ? "claude" : "codex")) }
        func run(_ count: Int) async -> (reads: Int, median: Double, offMain: Bool) {
            let feed = LinkFeed(source: source, taps: false)
            let kept = (0..<count).map { _ in KeptClient() }
            let clients = kept.map { $0.make() }
            for client in clients { feed.attach(client) }
            feed.tick()
            let scheduled = watched(feed)
            let before = source.metaReads
            for round in 0..<30 {
                chats[round % chats.count].controls.mode = "mode-\(count)-\(round)"
                await scheduled.next()
                feed.tick()
            }
            let times = feed.tickTimes.suffix(30).map { Double($0.components.attoseconds) / 1e12 + Double($0.components.seconds) * 1e6 }.sorted()
            let offMain = kept.allSatisfy { !$0.onMain.contains(true) }
            for client in clients { feed.detach(client) }
            return (source.metaReads - before, times[times.count / 2], offMain)
        }
        let one = await run(1)
        let two = await run(2)
        print("link feed: main-thread tick median, 1 phone \(String(format: "%.0f", one.median)) µs, 2 phones \(String(format: "%.0f", two.median)) µs")
        #expect(one.reads == two.reads)
        #expect(one.offMain && two.offMain)
    }

    @Test func aPhoneGetsTheControlsItMayChangeAndTheMacsRecents() throws {
        let source = CountingSource()
        let feed = LinkFeed(source: source, taps: false)
        let chat = try source.add()
        let account = LinkAccountState(
            status: "signedIn", email: "owner@example.com", plan: nil, workspace: nil, method: nil, privacy: false, logins: [], methods: [],
            workingChats: 0, flow: nil)
        source.extrasMade = LinkExtras(
            mac: MacState(recents: [.init(id: "r_1", name: "kore", path: "~/Code/Projects/kore")], canReopenWindow: true, stayAwake: nil, arsenalTiers: ["watch"]),
            clis: [CLIState(provider: "claude", models: [.init(id: "haiku", name: "Haiku", efforts: [], fast: false, auto: false)], effortScale: [], account: account)])
        let phone = KeptClient(), doorbell = KeptClient(), full = KeptClient()
        let cp = phone.make(), cd = doorbell.make(phone: false), cf = full.make(full: true, phone: false)
        for c in [cp, cd, cf] { feed.attach(c) }
        feed.tick()
        guard case .snapshot(_, _, let asked, let askedExtras)? = phone.messages.first,
              case .snapshot(_, _, let standard, let standardExtras)? = doorbell.messages.first,
              case .snapshot(_, _, let fully, let fullExtras)? = full.messages.first
        else { Issue.record("no snapshots"); return }
        let a = try #require(asked.first), d = try #require(standard.first), f = try #require(fully.first)
        #expect(a.controls != nil && a.arsenal == "off" && a.can.rename == true)
        #expect(d.controls == nil && d.arsenal == nil)
        #expect(a.allowedModeIds == d.allowedModeIds)
        #expect(f.controls != nil)
        #expect(askedExtras?.mac?.recents.map(\.id) == ["r_1"] && askedExtras?.mac?.canReopenWindow == true)
        #expect(askedExtras?.clis?.first?.models.map(\.id) == ["haiku"] && askedExtras?.clis?.first?.account == nil)
        #expect(fullExtras?.clis?.first?.account?.email == "owner@example.com")
        #expect(standardExtras == nil)
        _ = chat
        for c in [cp, cd, cf] { feed.detach(c) }
    }

    @Test func theMacsDraftReachesAPhoneOnceTypingRests() async throws {
        let source = CountingSource()
        let feed = LinkFeed(source: source, taps: false)
        let chat = try source.add()
        let phone = KeptClient()
        let client = phone.make()
        feed.attach(client)
        feed.tick()
        func draft(_ message: LinkMessage?) -> (String?, Int?) {
            switch message {
            case .snapshot(_, _, let chats, _)?, .delta(_, _, let chats?, _, _, _)?: (chats.first?.controls?.draft, chats.first?.controls?.draftRev)
            default: (nil, nil)
            }
        }
        #expect(draft(phone.messages.first) == ("", nil))
        chat.draft = "half a thou"
        feed.draftTyped(chat)
        chat.draft = "half a thought"
        feed.draftTyped(chat)
        feed.keepDrafts()
        feed.tick()
        #expect(draft(phone.messages.last) == ("half a thought", 1))
        let sent = phone.messages.count
        feed.draftTyped(chat)
        feed.keepDrafts()
        feed.tick()
        #expect(phone.messages.count == sent)
        chat.draft = ""
        feed.draftTyped(chat)
        feed.keepDrafts()
        feed.tick()
        #expect(draft(phone.messages.last) == ("", 2))
        chat.draft = String(repeating: "x", count: LinkPolicy.maxText + 1)
        feed.draftTyped(chat)
        feed.keepDrafts()
        feed.tick()
        #expect(draft(phone.messages.last) == (nil, 3))
        feed.detach(client)
    }

    @Test func aPhonesDraftShowsInTheMacsComposer() throws {
        let source = CountingSource()
        let chat = try source.add()
        var changes = 0
        chat.onDraftChanged = { changes += 1 }
        chat.linkSetDraft("left half typed on the phone")
        #expect(chat.draft == "left half typed on the phone" && chat.linkDraft == "left half typed on the phone")
        #expect(changes > 0)
        let before = changes
        chat.linkSetDraft("left half typed on the phone")
        #expect(changes == before)
        chat.linkSetDraft("")
        #expect(chat.draft.isEmpty && chat.command == nil)
    }

    @Test func aPhoneSeesWhenAChatLastDidSomethingAndItsLastWord() throws {
        let source = CountingSource()
        let feed = LinkFeed(source: source, taps: false)
        let chat = try source.add()
        let phone = KeptClient(), doorbell = KeptClient()
        let cp = phone.make(), cd = doorbell.make(phone: false)
        feed.attach(cp)
        feed.attach(cd)
        feed.tick()
        func meta(_ client: KeptClient) -> ChatMeta? {
            switch client.messages.last {
            case .snapshot(_, _, let chats, _)?, .delta(_, _, let chats?, _, _, _)?: chats.first
            default: nil
            }
        }
        #expect(meta(phone)?.lastAt == nil && meta(phone)?.last == nil)
        let before = Int64(Date().timeIntervalSince1970 * 1000)
        feed.noted(chat, .userMessage(text: "\n  land the drafts branch  \nthen rebase", attachments: []))
        feed.tick()
        let made = try #require(meta(phone))
        #expect(made.last == "You: land the drafts branch")
        #expect((made.lastAt ?? 0) >= before)
        #expect(meta(doorbell)?.lastAt == nil && meta(doorbell)?.last == nil)
        feed.detach(cp)
        feed.detach(cd)
    }

    @Test func aLastLineIsOneCappedLine() {
        #expect(ChatMeta.lastLine("\n\n  Done.  \nmore", mine: false) == "Done.")
        #expect(ChatMeta.lastLine("   \n ", mine: true) == nil)
        let long = ChatMeta.lastLine(String(repeating: "a", count: 500), mine: true)
        #expect(long?.count == ChatMeta.lastCap && long?.hasPrefix("You: ") == true && long?.hasSuffix("…") == true)
    }
}
