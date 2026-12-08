import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol

/// The owner's name for a box (S5, `BoxName`): an owner Mac's push carries it, the box keeps it
/// and says it to its phones (a link up now hears `box.named`, a later one its welcome), so a
/// phone shows it while the Mac is away. Before any (an older Mac), the box says its host name as
/// it did. The live link, a fake network.
@Suite("box name", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct BoxNameTests {
    func up(_ rig: NetRig, _ device: Device) async throws -> Dialled {
        let dialled = try rig.dial(device, route: .tailnet)
        try await dialled.until { dialled.types.contains("snapshot") || dialled.closed != nil }
        #expect(dialled.up, "\(dialled.closed ?? "")")
        return dialled
    }

    func frames(_ dialled: Dialled, _ type: String) -> [[String: Any]] {
        dialled.got.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }.filter { $0["t"] as? String == type }
    }

    func host(_ dialled: Dialled) throws -> [String: Any] {
        try #require(frames(dialled, "welcome").first?["host"] as? [String: Any])
    }

    /// A Mac's push: the phones it issued (`records`, else the merge removes them) and the name.
    func push(_ link: Dialled, _ id: String, records: [DeviceRecord] = [], name: String?) async throws {
        try link.sendRaw(DevicesWire.encode(DevicesWire.Set(id: id, rev: 0, records: records, merge: true, name: name)))
        try await link.until { link.got.compactMap { DevicesWire.decode(DevicesWire.Result.self, $0) }.contains { $0.id == id } }
    }

    @Test func theNameTheOwnerGaveTheBoxReachesItsPhones() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let mac = Device("mac"), phone = Device("pixel", kind: .phone)
        try rig.allow(mac)
        try rig.allow(phone, issuedBy: mac.id)
        let issued = try #require(try rig.store.book.record(phone.id))
        let pixel = try await up(rig, phone)
        // Not named yet (an older Mac's box): its host name, as before, and no `named`.
        let before = try host(pixel)
        #expect(before["named"] == nil && before["name"] as? String == ProcessInfo.processInfo.hostName)
        let link = try await up(rig, mac)
        // An older Mac's push names nothing.
        try await push(link, "p0", records: [issued], name: nil)
        #expect(rig.rig.host.ownerName == nil && HostDaemon.keptName(rig.rig.paths) == nil)
        // Renamed on the Mac: kept, journaled, told to the phone linked now.
        try await push(link, "p1", records: [issued], name: "  build box ")
        #expect(rig.rig.host.ownerName == "build box" && rig.rig.host.deviceName == "build box")
        #expect(HostDaemon.keptName(rig.rig.paths) == "build box")
        #expect(journal.audit("box named").contains { $0.contains(mac.id.uuidString.lowercased()) })
        try await pixel.until { frames(pixel, BoxName.told).contains { $0["name"] as? String == "build box" } }
        // The Mac away now: a phone that links later reads it in the welcome.
        link.session.close("away")
        let later = try await up(rig, phone)
        let after = try host(later)
        #expect(after["named"] as? String == "build box" && after["name"] as? String == "build box")
        // The same name again, or none: nothing more is told.
        let link2 = try await up(rig, mac)
        try await push(link2, "p2", records: [issued], name: "build box")
        try await push(link2, "p3", records: [issued], name: nil)
        try await push(link2, "p4", records: [issued], name: "\u{7}")
        #expect(frames(later, BoxName.told).isEmpty && rig.rig.host.ownerName == "build box")
    }

    /// `box-named.json`'s welcomes, as the Mac's link reads them: a named box's and an older one's.
    @Test func theFixturesWelcomesRead() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/link/v2/box-named.json")
        let fixture = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        func host(_ key: String) throws -> LinkMessage.Host {
            let host = try #require((fixture[key] as? [String: Any])?["host"])
            return try JSONDecoder().decode(LinkMessage.Host.self, from: JSONSerialization.data(withJSONObject: host))
        }
        let named = try host("welcome"), older = try host("older")
        #expect(named.named == "build box" && named.name == "build box" && older.named == nil)
    }

    @Test func aPhoneCantNameTheBox() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac"), phone = Device("pixel", kind: .phone)
        try rig.allow(mac)
        try rig.allow(phone, issuedBy: mac.id)
        let pixel = try await up(rig, phone)
        try await push(pixel, "p1", name: "mine now")
        #expect(rig.rig.host.ownerName == nil && HostDaemon.keptName(rig.rig.paths) == nil)
    }
}
