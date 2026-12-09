import Foundation
import KoreCore
import Testing

@testable import HostClient
@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// Frame compression on the link (0.3.14, the replica doc's §7b and its G13 row): the shared
/// fixture read both ways, the urgent lane never behind a large frame being deflated, and byte
/// counters per frame type on a real box over its socket, compressed and not: a reconnect, one
/// streaming chat, and a pair where one side is from before.
@Suite("link frame compression", .serialized)
@MainActor
struct LinkZipTests {
    static let fixture: [String: Any] = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/link/v2/zip.json")
        return (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
    }()

    static func b64(_ text: Any?) -> Data { Data(base64Encoded: text as? String ?? "") ?? Data() }

    /// The phone's side reads the same file (`LinkZipTest.kt`): the bytes as they go, both ways.
    @Test func theSharedFixtureReadsBothWays() throws {
        let f = Self.fixture
        #expect(f["marker"] as? String == "1f" && f["threshold"] as? Int == LinkZip.threshold && f["cap"] as? String == LinkZip.cap)
        #expect(f["capsType"] as? String == LinkZip.capsType && Data((f["capsMessage"] as? String ?? "").utf8) == LinkZip.capsMessage)
        #expect(LinkZip.saysCaps(LinkZip.capsMessage))
        for case let one as [String: Any] in f["cases"] as? [Any] ?? [] {
            let (json, packed) = (Self.b64(one["json"]), Self.b64(one["packed"]))
            #expect(try LinkZip.unpack(packed, max: LinkFrame.outboundMax) == json, "\(one["name"] ?? "")")
            let mine = LinkZip.pack(json)
            #expect(try LinkZip.unpack(mine, max: LinkFrame.outboundMax) == json)
            if json.count > LinkZip.threshold {
                #expect(LinkZip.isPacked(mine) && mine.count * 4 < json.count, "deflated at least 4 times: \(json.count) → \(mine.count)")
            } else {
                #expect(mine == json && packed == json)
            }
        }
        // A small frame standing for a huge one, and a broken one: refused.
        let bomb = try #require(f["bomb"] as? [String: Any])
        #expect(throws: LinkZip.Unreadable.self) { try LinkZip.unpack(Self.b64(bomb["packed"]), max: LinkFrame.inboundMax) }
        #expect(try LinkZip.unpack(Self.b64(bomb["packed"]), max: 2 << 20).count == bomb["inflated"] as? Int)
        #expect(throws: LinkZip.Unreadable.self) { try LinkZip.unpack(Self.b64(f["corrupt"]), max: LinkFrame.inboundMax) }
        // JSON never starts with the marker; a frame that wouldn't shrink goes as it is.
        let random = Data((0..<4096).map { _ in UInt8.random(in: 0...255) })
        #expect(LinkZip.pack(random) == random)
    }

    /// INV-16: a Stop or a lower sent while a large frame is being deflated goes first; the
    /// lane's other frames keep their order.
    @Test func anUrgentFrameNeverWaitsBehindALargeOne() async throws {
        let lane = LinkZipLane()
        lane.on = true
        let gate = DispatchSemaphore(value: 0)
        lane.pack = { data in
            gate.wait()
            return LinkZip.pack(data)
        }
        final class Wire: @unchecked Sendable {
            var order: [String] = []
        }
        let wire = Wire()
        func put(_ name: String, _ size: Int, urgent: Bool = false) {
            var payload = Data(#"{"t":"\#(name)","pad":""#.utf8)
            payload.append(Data(repeating: UInt8(ascii: "a"), count: size))
            payload.append(Data(#""}"#.utf8))
            lane.send(payload, urgent: urgent) { _ in wire.order.append(name) }
        }
        put("big", 300_000)
        put("small", 100)
        put("stop", 100, urgent: true)
        #expect(wire.order == ["stop"])
        gate.signal()
        #expect(await until(5) { wire.order.count == 3 })
        #expect(wire.order == ["stop", "big", "small"])
        #expect(lane.bytes.sent["big"]?.wire ?? .max < 2000 && lane.bytes.sent["small"]?.wire == lane.bytes.sent["small"]?.raw)
    }

    // MARK: G13, on a real box

    /// A box with `chats` chats (a long title each), and a Mac on it; `deflate`: both ends from 0.3.14.
    func linked(_ rig: BoxRig, drops: DropLink, chats: Int = 30, mac: Bool = true, box: Bool = true) async throws -> HostConnection {
        rig.host.offersDeflate = box
        for index in 0..<chats {
            _ = try #require(rig.host.newChat(
                folder: rig.folder.path, provider: index.isMultiple(of: 2) ? "claude" : "codex", modelId: nil,
                title: "Chat \(index): the release notes, the box window and the phone's list"))
        }
        let connection = drops.connection(rig)
        connection.takesDeflate = mac
        connection.backoff = [.milliseconds(20)]
        connection.retain()
        #expect(await until(30) { connection.isOnline })
        await settled(connection)
        return connection
    }

    /// Until nothing more comes for a while.
    func settled(_ connection: HostConnection) async {
        var last = -1
        var still = 0
        for _ in 0..<400 where still < 20 {
            let now = LinkBytes.total(connection.linkBytes.received).wire + LinkBytes.total(connection.linkBytes.sent).wire
            still = now == last ? still + 1 : 0
            last = now
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    struct Measured {
        var raw = 0
        var wire = 0
        var types: [String: LinkBytes.Count] = [:]
    }

    /// What a drop and its redial bring, nothing having changed meanwhile. `catchUp`: the Mac names
    /// the revision it holds (S4a), else it names none and takes a snapshot.
    func reconnect(mac: Bool, box: Bool, catchUp: Bool = false) async throws -> Measured {
        let rig = try BoxRig()
        defer { rig.finish() }
        let drops = DropLink()
        let connection = try await linked(rig, drops: drops, mac: mac, box: box)
        defer { connection.release() }
        connection.linkBytes.reset()
        if !catchUp { connection.forgetBoxAt() }
        drops.end()
        #expect(await until(30) { drops.dials == 2 && connection.isOnline })
        await settled(connection)
        let got = connection.linkBytes.received
        let total = LinkBytes.total(got)
        return Measured(raw: total.raw, wire: total.wire, types: got)
    }

    static func line(_ name: String, _ m: Measured) -> String {
        let types = m.types.sorted { $0.value.raw > $1.value.raw }.prefix(5).map { "\($0.key) \($0.value.raw)→\($0.value.wire)" }.joined(separator: ", ")
        return "G13 \(name): \(m.raw) B → \(m.wire) B on the wire (\(types))"
    }

    /// A reconnect with nothing changed that takes a snapshot: the welcome and snapshot come
    /// deflated, at least 4 times smaller; the same box and Mac without it send every byte as it
    /// is. One that names its revision (S4a) takes a catch-up, smaller than even the deflated one.
    @Test func aReconnectCostsAFractionDeflated() async throws {
        let on = try await reconnect(mac: true, box: true)
        let off = try await reconnect(mac: false, box: true)
        let caught = try await reconnect(mac: true, box: true, catchUp: true)
        print(Self.line("reconnect, deflated", on))
        print(Self.line("reconnect, plain", off))
        print(Self.line("reconnect, caught up", caught))
        #expect(caught.wire < on.wire && caught.types["snapshot"] == nil, "\(caught.types.keys.sorted())")
        #expect(off.raw > 8_000 && off.wire == off.raw)
        #expect(on.raw > 8_000 && on.wire * 4 < on.raw, "\(on.raw) → \(on.wire)")
        // Per frame type: the large ones shrink, the small ones go as they were.
        for (type, count) in on.types {
            if count.raw / max(count.frames, 1) > 4 * LinkZip.threshold { #expect(count.wire * 2 < count.raw, "\(type)") }
            if count.raw <= LinkZip.threshold { #expect(count.wire == count.raw, "\(type)") }
        }
    }

    /// One chat streaming a long answer to a Mac that follows it: its event frames deflated.
    func streaming(deflate: Bool) async throws -> Measured {
        let rig = try BoxRig()
        defer { rig.finish() }
        let connection = try await linked(rig, drops: DropLink(), chats: 0, mac: deflate)
        defer { connection.release() }
        let (chat, _) = rig.chat(connection, id: nil)
        await chat.startOnce()
        connection.linkBytes.reset()
        let text = (0..<200).map { "Line \($0): what the box's chat wrote back, word for word, as it streamed." }.joined(separator: "\n")
        #expect(chat.sendFromLink(text))
        #expect(await until(30) { (rows(chat, .answer).last ?? "").hasSuffix("as it streamed.") && !chat.isBusy })
        await settled(connection)
        let got = connection.linkBytes.received
        let total = LinkBytes.total(got)
        return Measured(raw: total.raw, wire: total.wire, types: got)
    }

    @Test func oneStreamingChatsEventsGoDeflated() async throws {
        let on = try await streaming(deflate: true)
        let off = try await streaming(deflate: false)
        print(Self.line("streaming chat, deflated", on))
        print(Self.line("streaming chat, plain", off))
        #expect(off.wire == off.raw && off.raw > 20_000)
        #expect(on.wire * 3 < on.raw, "\(on.raw) → \(on.wire)")
    }

    /// One end from before: a box that doesn't offer it gets and sends plain frames; a Mac that
    /// doesn't say it reads them gets plain frames and sends them; both still work.
    @Test func aPairWithOneEndFromBeforeStaysPlain() async throws {
        for (mac, box) in [(true, false), (false, true)] {
            let rig = try BoxRig()
            defer { rig.finish() }
            let connection = try await linked(rig, drops: DropLink(), chats: 12, mac: mac, box: box)
            defer { connection.release() }
            let (chat, _) = rig.chat(connection, id: nil)
            await chat.startOnce()
            #expect(chat.sendFromLink(String(repeating: "a long line from before; ", count: 200)))
            #expect(await until(30) { !(rows(chat, .answer).last ?? "").isEmpty && !chat.isBusy }, "mac \(mac) box \(box)")
            await settled(connection)
            let (got, sent) = (LinkBytes.total(connection.linkBytes.received), LinkBytes.total(connection.linkBytes.sent))
            #expect(got.raw > 4_000 && got.wire == got.raw && sent.wire == sent.raw, "mac \(mac) box \(box): \(got) \(sent)")
            #expect(rig.host.provenClients.allSatisfy { !$0.zipOut })
        }
    }
}
