import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// A box chat's Device ends on the box at the time the Mac gave with it (the owner via Kore-main,
/// 2026-12-07): the box ends it by its own clock, kept across a restart, whether or not a Mac is
/// linked, so the Mac and the box agree with no Mac. Device with no end (a phone's, an older
/// Mac's, a move's) is Window on the box.
@Suite("kore-host, a box chat's Device ends at its time", .serialized, .ownClock)
@MainActor
struct ArsenalDeviceEndTests {
    /// The box's hand clock and the timers set on it.
    @MainActor final class Clock {
        var now = Date(timeIntervalSince1970: 2_000_000_000)
        var timers: [(at: Date, work: @MainActor () -> Void)] = []

        func tick() {
            let due = timers.filter { $0.at <= now }
            timers.removeAll { $0.at <= now }
            for timer in due { timer.work() }
        }
    }

    static let day: TimeInterval = 24 * 60 * 60

    static func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    /// A box with one chat, a full client on it (the Mac), and the clock in hand.
    func rig() async throws -> (HostRig, HostChat, StreamClient, Clock, () -> Void) {
        let clock = Clock()
        let kept = (HostChat.now, HostChat.at)
        HostChat.now = { clock.now }
        HostChat.at = { date, work in clock.timers.append((date, work)) }
        let rig = try HostRig()
        try rig.host.start()
        rig.host.services.backend = { _, _ in StreamStandIn() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku"))
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        return (rig, hc, client, clock, {
            rig.finish()
            (HostChat.now, HostChat.at) = kept
        })
    }

    /// Device with its end: Device to the second before; at it, Window on the box at once (the
    /// Mac gone, the timer not run yet), then written, said in the meta, journaled.
    @Test func theBoxEndsDeviceAtItsTimeWithNoMacLinked() async throws {
        let (rig, hc, client, clock, done) = try await rig()
        defer { done() }
        let until = Self.ms(clock.now.addingTimeInterval(Self.day))
        #expect(try await client.call(hc.id, .setArsenal("device", until: until)).ok)
        #expect(hc.arsenal == "device" && rig.host.tier(hc) == .device && HostMeta.meta(hc, raise: true).arsenal == "device")
        #expect(clock.timers.map { Self.ms($0.at) } == [until])

        // The Mac goes.
        client.close()
        clock.now = clock.now.addingTimeInterval(Self.day - 1)
        #expect(rig.host.tier(hc) == .device)
        clock.now = clock.now.addingTimeInterval(1)
        #expect(hc.arsenal == "own" && rig.host.tier(hc) == .own && HostMeta.meta(hc, raise: true).arsenal == "own")
        let stamped = hc.record.settingsAt
        clock.tick()
        #expect(hc.record.arsenal == "own" && hc.record.arsenalUntil == nil && hc.record.settingsAt != stamped)
    }

    /// Kept across a restart: still Device before its end, its timer set again; restarted after
    /// it, Window, written at once.
    @Test func keptAcrossARestartAndEndedAfterIt() async throws {
        let (rig, hc, client, clock, done) = try await rig()
        defer { done() }
        let id = hc.id
        let until = Self.ms(clock.now.addingTimeInterval(Self.day))
        #expect(try await client.call(hc.id, .setArsenal("device", until: until)).ok)
        client.close()

        clock.now = clock.now.addingTimeInterval(60 * 60)
        clock.timers = []
        rig.restart()
        let again = try #require(rig.host.chat(id))
        #expect(again.arsenal == "device" && again.record.arsenalUntil == until && clock.timers.map { Self.ms($0.at) } == [until])

        clock.now = clock.now.addingTimeInterval(Self.day)
        clock.timers = []
        rig.restart()
        let after = try #require(rig.host.chat(id))
        #expect(after.arsenal == "own" && after.record.arsenal == "own" && after.record.arsenalUntil == nil && clock.timers.isEmpty)
    }

    /// Device with no end (a phone's, an older Mac's) is Window on the box; a lower tier drops an
    /// end; a new end from the Mac moves it.
    @Test func deviceWithNoEndIsWindowHere() async throws {
        let (rig, hc, client, clock, done) = try await rig()
        defer { done() }
        defer { client.close() }
        #expect(try await client.call(hc.id, .setArsenal("device")).ok)
        #expect(hc.arsenal == "own" && rig.host.tier(hc) == .own && clock.timers.isEmpty)
        // That Window is the box's own word: a raise names the version it saw (S1).
        let until = Self.ms(clock.now.addingTimeInterval(Self.day))
        #expect(try await client.call(hc.id, .setArsenal("drive", until: until, rev: hc.record.arsenalRev)).ok)
        #expect(hc.arsenal == "drive" && hc.record.arsenalUntil == nil)
        #expect(try await client.call(hc.id, .setArsenal("device", until: until, rev: hc.record.arsenalRev)).ok)
        let later = until + 1000
        #expect(try await client.call(hc.id, .setArsenal("device", until: later, rev: hc.record.arsenalRev)).ok)
        #expect(hc.arsenal == "device" && hc.record.arsenalUntil == later)
    }

    /// The end rides the wire with the tier: a message's call, a follow, `chat.setArsenal`.
    @Test func theEndRidesTheWire() throws {
        let call = ChatCall(id: "c1", chatId: "x", command: .setArsenal("device", until: 5), arsenal: "device", arsenalUntil: 7)
        let back = try JSONDecoder().decode(ChatCall.self, from: StreamWire.encode(call))
        #expect(back.arsenal == "device" && back.arsenalUntil == 7)
        guard case .setArsenal(let tier, let until, _) = back.command else { return #expect(Bool(false), "\(back.command)") }
        #expect(tier == "device" && until == 5)
        let follow = try JSONDecoder().decode(ChatFollow.self, from: StreamWire.encode(ChatFollow(chatId: "x", after: nil, log: nil, arsenal: "device", arsenalUntil: 9)))
        #expect(follow.arsenalUntil == 9)
        // From an older Mac: no end.
        let old = try JSONDecoder().decode(ChatCall.self, from: Data(#"{"t":"chat.call","id":"c2","chatId":"x","command":{"type":"setArsenal","tier":"own"}}"#.utf8))
        guard case .setArsenal(let tier, let until, _) = old.command else { return #expect(Bool(false), "\(old.command)") }
        #expect(tier == "own" && until == nil && old.arsenalUntil == nil)
    }
}
