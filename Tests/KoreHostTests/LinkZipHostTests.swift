import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// Frame compression over KoreNet (0.3.14, the replica doc's §7b): the box sends its welcome and
/// snapshot as soon as the session is up, before any link message, so a client says it reads
/// deflated frames in its KoreNet hello (`linkCaps`) and gets them from its first frame, the first
/// link and every redial. A client from before says nothing there and gets plain frames.
@Suite("link frame compression on a box over KoreNet", .serialized)
@MainActor
struct LinkZipHostTests {
    static func type(_ frame: Data) -> String? {
        (try? LinkZip.unpack(frame, max: LinkFrame.outboundMax)).flatMap(StreamWire.type)
    }

    @Test func aHelloThatSaysItGetsTheWelcomeOnDeflatedFromTheFirstLink() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        for index in 0..<30 {
            _ = try #require(rig.rig.host.newChat(
                folder: rig.rig.folder.path, provider: "claude", modelId: nil, title: "Chat \(index): the release notes, the box window and the phone's list"))
        }
        let mac = Device("mac")
        try rig.allow(mac)
        func link(_ caps: [String]?) async throws -> Dialled {
            let d = try rig.dial(mac, linkCaps: caps)
            try await d.until { d.got.contains { Self.type($0) == "attn.state" } }
            return d
        }
        func snapshot(_ d: Dialled) throws -> Data { try #require(d.got.first { Self.type($0) == "snapshot" }) }

        // A client from before: its hello says nothing, every frame plain.
        let before = try await link(nil)
        let plain = try snapshot(before)
        #expect(!before.got.contains(where: LinkZip.isPacked) && plain.count > 4 * LinkZip.threshold)
        before.session.close("quit")

        // Its first link and a redial: deflated from the welcome on, read as it was.
        for _ in 0..<2 {
            let d = try await link([LinkZip.cap])
            let packed = try snapshot(d)
            #expect(LinkZip.isPacked(packed) && packed.count * 4 < plain.count, "\(plain.count) → \(packed.count)")
            #expect(StreamWire.type(try LinkZip.unpack(packed, max: LinkFrame.outboundMax)) == "snapshot")
            #expect(d.got.first.map { Self.type($0) } == "welcome")
            print("G13 KoreNet first-link snapshot: \(plain.count) B → \(packed.count) B")
            d.session.close("quit")
        }
    }

    /// A box from before never deflates, whatever the device says.
    @Test func aBoxThatDoesntOfferItStaysPlain() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        rig.rig.host.offersDeflate = false
        for index in 0..<30 {
            _ = rig.rig.host.newChat(folder: rig.rig.folder.path, provider: "codex", modelId: nil, title: "Chat \(index): a title long enough to fill a frame")
        }
        let mac = Device("mac")
        try rig.allow(mac)
        for _ in 0..<2 {
            let d = try rig.dial(mac, linkCaps: [LinkZip.cap])
            try await d.until { d.got.contains { Self.type($0) == "attn.state" } }
            try d.sendRaw(LinkZip.capsMessage)
            try await d.until { rig.rig.host.provenClients.contains { $0.linkBytes.received[LinkZip.capsType] != nil } }
            #expect(!d.got.contains(where: LinkZip.isPacked) && rig.rig.host.provenClients.allSatisfy { !$0.zipOut })
            d.session.close("quit")
        }
    }

    /// The type counted per frame is the top level's, whatever order the keys come in.
    @Test func theFramesTypeIsItsTopLevels() {
        #expect(LinkBytes.type(Data(#"{"a":{"t":"inner"},"list":[{"t":"x"},"t"],"t":"snapshot","w":[1,{"t":"y"}]}"#.utf8)) == "snapshot")
        #expect(LinkBytes.type(Data(#"{"t":"delta","x":1}"#.utf8)) == "delta")
        #expect(LinkBytes.type(Data(#"{"s":"a \"t\":\"no\" here","t" : "result"}"#.utf8)) == "result")
        #expect(LinkBytes.type(Data(#"{"x":{"t":"inner"}}"#.utf8)) == "?" && LinkBytes.type(Data("[1]".utf8)) == "?")
    }
}
