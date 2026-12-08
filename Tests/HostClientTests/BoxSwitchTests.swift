import Foundation
import HostClient
import KoreCore
@testable import KoreHost
import KoreNet
import LinkProtocol
import Testing

@testable import src

/// 0.3.14, S1's rest (F9, INV-16): the box has its own Arsenal switch, which only an owner's act
/// flips (two Macs never flip it back and forth); Stops and lowers go ahead of what was sent before
/// them; a box chat's tier comes from the box's state only.
@Suite("A box's Arsenal switch; Stops and lowers first", .serialized)
@MainActor
struct BoxSwitchTests {
    /// A second Mac on the same box, with a grant of its own.
    func secondMac(_ rig: BoxRig) throws -> HostConnection {
        let grant = try GrantStore(rig.host.paths.grants).allow("desk", control: .full, socket: rig.host.paths.socket)
        let path = rig.host.paths.socket.path
        return HostConnection(alias: "desk", cache: HostCache(alias: "desk", root: rig.root.appendingPathComponent("cache-desk"))) {
            DaemonTransport(path: path, grant: grant)
        }
    }

    /// A Mac's Stops, for one box (its link while `up` says so), in defaults of its own.
    func stops(_ key: String, _ connection: HostConnection, up: @escaping () -> Bool = { true }) throws -> (BoxStops, () -> Void) {
        let suite = "kore-switch-\(UUID().uuidString.prefix(6))"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let stops = BoxStops()
        stops.defaults = defaults
        stops.boxes = { [key] }
        stops.linked = { asked in asked == key && up() ? connection : nil }
        stops.switchRev = { _ in connection.arsenalSwitchRev }
        return (stops, { defaults.removePersistentDomain(forName: suite) })
    }

    @Test func twoMacsNeverFlipTheBoxsSwitchBackAndForth() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let a = rig.connection()
        a.retain()
        defer { a.release() }
        let b = try secondMac(rig)
        b.retain()
        defer { b.release() }
        #expect(await until { a.isOnline && b.isOnline })
        #expect(a.caps.contains(HostConnection.arsenalSwitchCap) && a.arsenalSwitchRev == 0 && !a.arsenalOff)
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        #expect(rig.host.tierSaid("drive", until: nil, rev: hc.record.arsenalRev ?? 0, hc) == nil)

        // Mac A's switch off: the box's chats stop and its own switch goes off, kept on disk; Mac B
        // sees it.
        let (stopsA, endA) = try stops("local", a)
        defer { endA() }
        stopsA.switched(false)
        #expect(await until { !rig.host.arsenalSwitch.on && b.arsenalOff && stopsA.switchOwed.isEmpty && stopsA.owed.isEmpty })
        #expect(hc.arsenal == nil && HostSwitch.load(rig.host.paths) == rig.host.arsenalSwitch)

        // Mac B owes nothing: its link coming up says nothing, and its memory of Drive (no
        // version) is refused.
        var bUp = true
        let (stopsB, endB) = try stops("desk", b) { bUp }
        defer { endB() }
        stopsB.linkedUp("desk", b)
        let remembered = await b.call(hc.id, .setArsenal("drive", until: nil, rev: nil))
        #expect(!remembered.ok && remembered.code == .conflict && hc.arsenal == nil && !rig.host.arsenalSwitch.on, "\(remembered)")

        // The owner raises it on Mac B, on the version seen: the box's switch comes on with it.
        let raise = await b.call(hc.id, .setArsenal("own", until: nil, rev: hc.record.arsenalRev))
        #expect(raise.ok && hc.arsenal == "own" && rig.host.arsenalSwitch.on, "\(raise)")
        #expect(await until { !a.arsenalOff })

        // Mac B's switch turned on while it's away, as the box was then; Mac A turns it off after.
        // B's on, said once it's back, is older: A's off stands, and B owes nothing more.
        bUp = false
        stopsB.switched(true)
        stopsA.switched(false)
        #expect(await until { !rig.host.arsenalSwitch.on && stopsA.switchOwed.isEmpty })
        bUp = true
        stopsB.linkedUp("desk", b)
        #expect(await until { stopsB.switchOwed.isEmpty })
        #expect(!rig.host.arsenalSwitch.on)

        // Mac A turns it on: on, on a newer version.
        let rev = rig.host.arsenalSwitch.rev
        stopsA.switched(true)
        #expect(await until { rig.host.arsenalSwitch.on && rig.host.arsenalSwitch.rev == rev + 1 && !b.arsenalOff })
    }

    /// INV-16: a lower and a Stop all ride the urgent lane; a raise keeps its place.
    @Test func lowersAndStopsGoAheadRaisesKeepTheirPlace() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let seen = Lanes()
        let (path, grant) = (rig.host.paths.socket.path, rig.grant)
        let connection = HostConnection(alias: "local", cache: HostCache(alias: "local", root: rig.root.appendingPathComponent("cache"))) {
            LaneTransport(DaemonTransport(path: path, grant: grant), seen)
        }
        connection.retain()
        defer { connection.release() }
        #expect(await until { connection.isOnline })
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        var mine: String?
        let link = LinkChatBackend(connection: connection, provider: .claude, folder: rig.folder.path, chatId: hc.id)
        link.arsenal = { mine }
        link.onArsenal = { mine = $0 }
        try await link.start()
        #expect(await until { connection.chats[hc.id] != nil })

        mine = "drive"
        link.sayArsenal("drive")
        #expect(await until { hc.arsenal == "drive" })
        mine = "watch"
        link.sayArsenal("watch")
        #expect(await until { hc.arsenal == "watch" })
        #expect(seen.urgent(tier: "drive") == false && seen.urgent(tier: "watch") == true)

        let (stops, end) = try stops("local", connection)
        defer { end() }
        stops.stopAll()
        #expect(await until { hc.arsenal == nil && stops.owed.isEmpty })
        #expect(seen.stops.allSatisfy { $0 } && !seen.stops.isEmpty)
        await link.close()
    }

    /// On KoreNet the urgent lane is a stream of its own on the interactive queue: a lower sent
    /// after a large message already started is whole on the wire before it.
    @Test func theUrgentLaneOvertakesALargeMessage() throws {
        var scheduler = NetScheduler(credit: 1 << 20)
        let big = Data(repeating: 7, count: NetFrame.maxPayload * 8)
        scheduler.enqueue(big, queue: .interactive, stream: NetTransport.stream)
        _ = scheduler.next()
        scheduler.enqueue(Data("lower".utf8), queue: .interactive, stream: NetTransport.urgentStream)
        // Which message is whole first: the lower's one frame, before the large one's last.
        var whole: [Int] = []
        while let frame = scheduler.next() {
            if !frame.flags.contains(.more) { whole.append(frame.payload.count) }
        }
        #expect(NetTransport.urgentStream != NetTransport.stream)
        #expect(whole.first == "lower".utf8.count && whole.count == 2)
    }

    /// A box that versions its tiers: the Mac's kept tier isn't read for its chats (only the
    /// box's state is); an older box's chat gets it on its first state, as before.
    @Test func aBoxChatsTierComesFromTheBoxsStateOnly() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let connection = rig.connection()
        connection.retain()
        defer { connection.release() }
        #expect(await until { connection.isOnline })
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        #expect(rig.host.tierSaid("own", until: nil, rev: hc.record.arsenalRev ?? 0, hc) == nil)
        var kept = 0
        var mine: String?
        let link = LinkChatBackend(connection: connection, provider: .claude, folder: rig.folder.path, chatId: hc.id)
        link.arsenal = { mine }
        link.onArsenal = { mine = $0 }
        link.keptArsenal = { kept += 1 }
        try await link.start()
        #expect(await until { mine == "own" })
        #expect(kept == 0)
        await link.close()
    }
}

/// Which tier calls and Stops went on the urgent lane.
@MainActor
final class Lanes {
    var calls: [(tier: String?, urgent: Bool)] = []
    var stops: [Bool] = []

    func urgent(tier: String) -> Bool? { calls.last { $0.tier == tier }?.urgent }

    func saw(_ data: Data, urgent: Bool) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if object["t"] as? String == "chat.call", let command = object["command"] as? [String: Any], command["type"] as? String == "setArsenal" {
            calls.append((command["tier"] as? String, urgent))
        }
        if let cmd = object["cmd"] as? [String: Any], cmd["type"] as? String == ControlKind.arsenalStopAll.rawValue { stops.append(urgent) }
    }
}

final class LaneTransport: HostTransport, @unchecked Sendable {
    private let inner: DaemonTransport
    private let lanes: Lanes
    var events: AsyncStream<TransportEvent> { inner.events }

    init(_ inner: DaemonTransport, _ lanes: Lanes) {
        self.inner = inner
        self.lanes = lanes
    }

    func start() throws { try inner.start() }
    func send(_ payload: Data) { send(payload, urgent: false) }
    func send(_ payload: Data, urgent: Bool) {
        MainActor.assumeIsolated { lanes.saw(payload, urgent: urgent) }
        inner.send(payload)
    }
    func close() { inner.close() }
}
