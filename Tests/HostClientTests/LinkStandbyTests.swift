import Foundation
@testable import HostClient
import KoreCore
import KoreNet
import KoreTrust
@testable import LinkProtocol
import Testing

/// Make before break (0.3.14, the owner's "seamless"; the replica doc's §7b, reconnect RCA cause
/// 2): the move from SSH to KoreNet dials KoreNet beside the live SSH link and moves over only
/// once the new link's first probe is answered. Chats followed go on from where they stand (no
/// gap, nothing twice, never shown as a relink), what SSH owed is answered there, and a KoreNet
/// link that never answers leaves SSH as it was, tried again later each time. In "korenet on the
/// Mac": its rigs share the switch.
extension NetLinkTests {
    /// A chat's follower that keeps every item as it comes, repeats and all.
    final class Recorder: HostFollower {
        let chatId: String?
        var seq: Int?
        var log: String?
        var seqs: [Int] = []
        var links: [Bool] = []

        init(_ id: String) { chatId = id }

        var following: ChatFollow? { chatId.map { ChatFollow(chatId: $0, after: seq, log: log) } }
        func streamed(_ events: ChatEvents) {
            log = events.log
            for item in events.items {
                seqs.append(item.s)
                seq = item.s
            }
        }
        func refused(_ message: String) {}
        func meta(_ meta: ChatMeta?) {}
        func linked(_ up: Bool) { links.append(up) }
    }

    static func events(_ chat: String, _ range: ClosedRange<Int>, live: Bool? = nil) -> Data {
        let items = range.map { StreamItem(s: $0, e: .userMessage(text: "line \($0)", attachments: [], id: "m\($0)")) }
        return (try? JSONEncoder().encode(ChatEvents(chatId: chat, log: "L1", items: items, live: live))) ?? Data()
    }

    /// A box at link 1.12 that keeps a link standing by (`beside` in its welcome).
    static func welcomeBeside(_ host: FakeHost) async {
        host.send(.challenge(nonce: "bm9uY2U="))
        _ = await host.take("hello")
        host.send(json: [
            "t": "welcome", "proto": ["major": 1, "minor": 12], "epoch": "e1", "host": ["name": "box-1", "koreVersion": "1", "kind": "box"],
            "providers": [], "policy": ["sendMaxLevel": 4, "control": "full"], "caps": ["tx", "control", "stream", LinkStandby.cap],
        ])
        host.send(.snapshot(rev: 1, windows: [], chats: [], extras: nil))
    }

    struct Rig {
        let root: URL
        let box: FakeNetBox
        let clock: VirtualClock
        let netUp: Box<Bool>
        let dials: Dials
        let connection: HostConnection
        let ups: Box<[Bool]>
        let ssh: FakeHost
        let follower: Recorder
    }

    /// A Mac linked over SSH to a box that keeps a link standing by, following chat c1, its
    /// tailnet not dialable yet.
    func standbyRig(_ name: String) async throws -> Rig {
        let root = netScratch()
        let (box, mac, book) = try pairedBox(root)
        box.caps = ["tx", "control", "stream", LinkStandby.cap]
        let clock = VirtualClock()
        let router = FakeRouter()
        let netUp = Box(false)
        let made = Box<HostConnection?>(nil)
        router.make = {
            guard netUp.value else { return nil }
            return netTransport(to: box, mac: mac, book: book, linkCaps: made.value?.dialsBeside == true ? [LinkStandby.hint] : nil, at: made.value?.boxAt)
        }
        let dials = Dials()
        let connection = link(name, router: router, dials: dials, clock: clock, root: root)
        made.value = connection
        let ups = Box<[Bool]>([])
        connection.onLink("standby-test") { ups.value.append($0) }
        connection.retain()
        let ssh = await dials.next()
        await Self.welcomeBeside(ssh)
        #expect(await until(10) { connection.isOnline })
        let follower = Recorder("c1")
        connection.follow(follower)
        #expect(await ssh.next("chat.follow") != nil)
        ssh.transport.send(Self.events("c1", 1...4, live: true))
        #expect(await until(10) { follower.seqs == [1, 2, 3, 4] })
        return Rig(root: root, box: box, clock: clock, netUp: netUp, dials: dials, connection: connection, ups: ups, ssh: ssh, follower: follower)
    }

    func finish(_ rig: Rig) {
        rig.connection.release()
        try? FileManager.default.removeItem(at: rig.root)
    }

    @Test func aMoveToKoreNetWithAChatStreamingHasNoGapNoRepeatAndNoRelink() async throws {
        let rig = try await standbyRig("mbb-move")
        defer { finish(rig) }
        let (connection, box, ssh, follower) = (rig.connection, rig.box, rig.ssh, rig.follower)
        // A command asked over SSH, its answer owed at the move.
        let pending = Task { await connection.command { HostWire.command(id: $0, type: "test.slow", [:]) } }
        let asked = try #require(await ssh.next("cmd"))

        // KoreNet can be dialled: beside SSH, which carries on meanwhile.
        rig.netUp.value = true
        connection.preferNet()
        #expect(connection.standingBy && connection.route != .net)
        #expect(await until(10) { box.commands("folders.list").count == 1 })
        #expect(box.hello(0)?.linkCaps == [LinkStandby.hint])
        ssh.transport.send(Self.events("c1", 5...6))
        #expect(await until(10) { follower.seqs.last == 6 })

        // Its probe answered: the move.
        let probe = try #require(box.commands("folders.list").first?["id"] as? String)
        box.reply(0, json: ["t": "result", "ok": true, "id": probe, "folders": [] as [Any]])
        #expect(await until(10) { connection.netMoves == 1 && connection.route == .net })
        #expect(await until(10) { !box.sent("chat.follow", session: 0).isEmpty })
        #expect(box.sent("link.take", session: 0).count == 1)
        #expect(box.sent("chat.follow", session: 0).first?["after"] as? Int == 6)

        // Item 7 late on the old link (not shown: the new one's catch-up brings it), then the
        // catch-up and one live on the new link.
        ssh.transport.send(Self.events("c1", 7...7))
        box.reply(0, data: Self.events("c1", 7...8, live: true))
        box.reply(0, data: Self.events("c1", 9...9))
        #expect(await until(10) { follower.seqs.last == 9 })
        #expect(follower.seqs == Array(1...9), "a gap or a repeat: \(follower.seqs)")
        // Never shown as a relink: the link and the chat were up throughout (the link said up
        // again, on KoreNet now; never down).
        #expect(rig.ups.value == [true, true] && follower.links.isEmpty)

        // What SSH owed comes there; then it's let go.
        #expect(connection.retiringOpen)
        ssh.send(json: ["t": "result", "id": asked["id"] ?? "", "ok": true])
        #expect(await pending.value.ok)
        #expect(await until(10) { !connection.retiringOpen })
        #expect(await ssh.next("bye") != nil)
        #expect(connection.isOnline && connection.route == .net && rig.dials.hosts.count == 1 && box.count == 1)
    }

    /// S4a beside make before break: the link dialled beside SSH names the revision the Mac holds,
    /// so the box sends what changed since (no snapshot). That catch-up is its state: it's probed,
    /// and the move goes. Meanwhile SSH went past that revision; the catch-up (each thing's state
    /// now) and what came after it on the new link are each taken once, in order, as the move goes:
    /// no relink, no dial again, the Mac at the box's newest revision.
    @Test func aLinkBesideThatCatchesUpMovesOverWithEachChangeTakenOnce() async throws {
        let rig = try await standbyRig("mbb-catchup")
        defer { finish(rig) }
        let (connection, box, ssh, follower) = (rig.connection, rig.box, rig.ssh, rig.follower)
        let (tabs, states) = (Box(0), Box(0))
        connection.onTabs("catchup-test") { tabs.value += 1 }
        connection.onSnapshot("catchup-test") { states.value += 1 }
        // Over SSH: revision 2, a chat come.
        ssh.send(.delta(rev: 2, windows: nil, chats: [Fixture.meta("c2")], removed: nil, extras: nil, since: nil))
        #expect(await until(10) { connection.boxAt?.rev == 2 && connection.chats["c2"] != nil })
        // The box's catch-up from what the hello names: revision 3, c3 come.
        let asked = Box<[Int]>([])
        box.catchUp = { since in
            asked.value.append(since)
            return .delta(rev: 3, windows: nil, chats: [Fixture.meta("c3")], removed: nil, extras: nil, since: since)
        }
        rig.netUp.value = true
        connection.preferNet()
        #expect(connection.standingBy)
        // Its catch-up is in: probed (it wasn't before: only a snapshot was).
        #expect(await until(10) { box.commands("folders.list").count == 1 })
        #expect(asked.value == [2] && box.snapshotBytes.isEmpty)
        // SSH goes on past it meanwhile (the box sends each link the same); so does the new link.
        let four = LinkMessage.delta(rev: 4, windows: nil, chats: [Fixture.meta("c3", title: "Three")], removed: nil, extras: nil, since: nil)
        ssh.send(.delta(rev: 3, windows: nil, chats: [Fixture.meta("c3")], removed: nil, extras: nil, since: nil))
        ssh.send(four)
        #expect(await until(10) { connection.boxAt?.rev == 4 })
        box.reply(0, data: (try? four.encoded()) ?? Data())
        let before = (tabs.value, states.value)
        let probe = try #require(box.commands("folders.list").first?["id"] as? String)
        box.reply(0, json: ["t": "result", "ok": true, "id": probe, "folders": [] as [Any]])
        #expect(await until(10) { connection.netMoves == 1 && connection.route == .net })
        // Each held frame taken once: the catch-up (its change, and the state it is: one tab watch
        // each, one state watch), then revision 4 (a tab watch); nothing again after.
        #expect(await until(10) { tabs.value == before.0 + 3 }, "\(tabs.value - before.0) tab watches")
        try await Task.sleep(for: .milliseconds(100))
        #expect(tabs.value == before.0 + 3 && states.value == before.1 + 1)
        #expect(connection.boxAt?.rev == 4 && connection.chats["c3"]?.title == "Three" && connection.chats["c2"] != nil)
        #expect(connection.isOnline && rig.ups.value == [true, true] && follower.links.isEmpty)
        #expect(rig.dials.hosts.count == 1 && box.count == 1)
        // Live on the new link from there.
        box.reply(0, data: (try? LinkMessage.delta(rev: 5, windows: nil, chats: nil, removed: ["c2"], extras: nil, since: nil).encoded()) ?? Data())
        #expect(await until(10) { connection.boxAt?.rev == 5 && connection.chats["c2"] == nil })
    }

    @Test func aKoreNetLinkBesideThatNeverAnswersLeavesSSHAsItWas() async throws {
        let rig = try await standbyRig("mbb-fail")
        defer { finish(rig) }
        let (connection, box, ssh, follower) = (rig.connection, rig.box, rig.ssh, rig.follower)
        rig.netUp.value = true
        connection.preferNet()
        #expect(await until(10) { box.commands("folders.list").count == 1 })
        // No answer within the handshake's and a probe's time.
        let limit = connection.handshakeLimit + connection.probeWait
        #expect(await rig.clock.pending(limit))
        rig.clock.advance(limit)
        #expect(await until(10) { !connection.standingBy })
        #expect(await until(10) { !box.established(0) })
        // SSH as it was: never dropped, still carrying.
        #expect(connection.isOnline && connection.route != .net && connection.netMoves == 0 && !ssh.closed && rig.dials.hosts.count == 1)
        ssh.transport.send(Self.events("c1", 5...5))
        #expect(await until(10) { follower.seqs.last == 5 })
        #expect(rig.ups.value == [true] && follower.links.isEmpty && follower.seqs == Array(1...5))
        #expect(box.sent("link.take").isEmpty && box.sent("chat.follow").isEmpty)
    }

    /// Each KoreNet link beside SSH that fails holds the next try off longer (40, 80, 160 s here),
    /// whatever asks meanwhile (the box's `net.node`, its node online): no flipping, SSH never dropped.
    @Test func failuresBesideHoldKoreNetOffLongerEachTimeAndNeverFlip() async throws {
        let rig = try await standbyRig("mbb-loop")
        defer { finish(rig) }
        let (connection, box) = (rig.connection, rig.box)
        connection.netRetryAfter = .seconds(40)
        rig.netUp.value = true
        connection.preferNet()
        for (round, hold) in [(1, 40), (2, 80), (3, 160)] {
            #expect(await until(10) { box.count == round }, "round \(round)")
            box.cut(round - 1)
            #expect(await until(10) { !connection.standingBy }, "round \(round)")
            // Asked again within the hold: nothing dialled.
            connection.preferNet()
            connection.preferNet()
            #expect(box.count == round && connection.isOnline && connection.route != .net)
            #expect(await rig.clock.pending(.seconds(hold)), "round \(round): no \(hold) s hold")
            rig.clock.advance(.seconds(hold - 1))
            #expect(box.count == round)
            rig.clock.advance(.seconds(1))
        }
        #expect(await until(10) { box.count == 4 })
        #expect(connection.netMoves == 0 && rig.dials.hosts.count == 1 && rig.ups.value == [true] && rig.follower.links.isEmpty)
    }

    /// Arsenal's c07: the box's new node heard online while the dial to its old one was still
    /// failing. That dial isn't a KoreNet failure: KoreNet is dialled again at once (the node
    /// that's up), not held off 30 s with nothing to clear it, and not SSH meanwhile.
    @Test func aNodeOnlineWhileAKoreNetDialFailsDialsKoreNetAgainNow() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let (box, mac, book) = try pairedBox(root)
        // The old node: it takes the session and never answers the link.
        box.welcomes = false
        let router = FakeRouter()
        router.make = { netTransport(to: box, mac: mac, book: book) }
        let dials = Dials()
        let clock = VirtualClock()
        let connection = link("c07-down", router: router, dials: dials, clock: clock, root: root)
        connection.retain()
        defer { connection.release() }
        // A failed KoreNet dial before (the second would hold KoreNet off).
        #expect(await until(10) { box.count == 1 && box.established(0) })
        box.cut(0)
        await welcome112(await dials.next())
        #expect(await until(10) { connection.isOnline })
        dials.hosts.last?.close()
        #expect(await clock.pending(Self.backoff[0]))
        clock.advance(Self.backoff[0])
        #expect(await until(10) { box.count == 2 && box.established(1) })
        // The new node online while this dial still waits; then this one fails.
        connection.peerOnline(cameOnline: true)
        box.cut(1)
        #expect(await until(10) { box.count == 3 }, "held off after a node came online")
        #expect(dials.hosts.count == 1, "SSH dialled instead of the node that came online")
    }

    /// The same beside SSH: the link dialled beside it fails after the node came online; it's
    /// dialled again now, not held.
    @Test func aNodeOnlineWhileTheLinkBesideFailsDialsAgainNotHeld() async throws {
        let rig = try await standbyRig("c07-beside")
        defer { finish(rig) }
        let (connection, box) = (rig.connection, rig.box)
        rig.netUp.value = true
        connection.preferNet()
        #expect(await until(10) { box.count == 1 })
        connection.peerOnline(cameOnline: true)
        #expect(box.count == 1 && connection.standingBy)
        box.cut(0)
        #expect(await until(10) { box.count == 2 && connection.standingBy }, "held off after a node came online")
        // A failure with no node news holds as before.
        box.cut(1)
        #expect(await until(10) { !connection.standingBy })
        connection.preferNet()
        #expect(box.count == 2 && connection.isOnline && connection.route != .net && rig.dials.hosts.count == 1)
    }

    /// A box from before (no `beside`): the move goes as it did, SSH let go first.
    @Test func aBoxFromBeforeMovesAsBefore() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let (box, mac, book) = try pairedBox(root)
        let router = FakeRouter()
        let netUp = Box(false)
        router.make = { netUp.value ? netTransport(to: box, mac: mac, book: book) : nil }
        let dials = Dials()
        let connection = link("mbb-old", router: router, dials: dials, clock: VirtualClock(), root: root)
        connection.retain()
        defer { connection.release() }
        let ssh = await dials.next()
        await welcome112(ssh)
        #expect(await until(10) { connection.isOnline })
        netUp.value = true
        connection.preferNet()
        #expect(!connection.standingBy)
        #expect(await until(10) { connection.route == .net && connection.isOnline })
        #expect(box.hello(0)?.linkCaps == nil && connection.netMoves == 0)
        #expect(await until(10) { ssh.closed })
    }
}
