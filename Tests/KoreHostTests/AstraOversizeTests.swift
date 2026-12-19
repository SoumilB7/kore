import Foundation
import LinkProtocol
import Testing

@testable import KoreHost

@Suite("astra: no answer drops the link")
@MainActor
struct AstraOversizeTests {
    static func object(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }

    @Test(arguments: [String(repeating: "log line 0123456789 abcdefghij\n", count: 50_000), String(repeating: "\"q\": \"\\\\\", é\n", count: 90_000)])
    func aBigTextReadIsCutToAFrameAndSaysSo(_ text: String) {
        let result = FilesResult(id: "r1", ok: true, path: "/home/me/app/big.log", kind: .text, size: Int64(text.utf8.count), text: text, mtime: 7)
        #expect(StreamWire.encode(result).count > LinkFrame.outboundMax)
        let sent = LinkClient.fitted(result)
        let back = Self.object(sent)
        let cut = back["text"] as? String ?? ""
        #expect(sent.count <= LinkFrame.outboundMax && back["truncated"] as? Bool == true && back["ok"] as? Bool == true)
        #expect(!cut.isEmpty && text.hasPrefix(cut) && cut.utf8.count > 400_000)
        #expect((try? LinkZip.unpack(LinkZip.pack(sent), max: LinkFrame.outboundMax)) != nil)
    }

    @Test func anyOtherAnswerTooBigIsRefusedByItsIdAndTheRestGoesAsItIs() {
        let entries = (0..<20_000).map { FileEntry(name: "file-\($0)-" + String(repeating: "x", count: 60), kind: .file, size: 1) }
        let listing = StreamWire.encode(FilesResult(id: "l1", ok: true, path: "/home/me/app", entries: entries))
        #expect(listing.count > LinkFrame.outboundMax)
        let refused = Self.object(LinkClient.within(listing))
        #expect(refused["id"] as? String == "l1" && refused["ok"] as? Bool == false && refused["code"] as? String == ResultCode.tooLarge.rawValue)
        #expect((refused["message"] as? String)?.hasPrefix("Too large to send over the link") == true)
        let small = StreamWire.encode(FilesResult(id: "s1", ok: true, path: "/home/me/app", entries: Array(entries.prefix(3))))
        #expect(LinkClient.within(small) == small)
        let event = Data(#"{"t":"events","chatId":"c1","pad":""#.utf8) + Data(repeating: 0x61, count: LinkFrame.outboundMax) + Data(#""}"#.utf8)
        #expect(LinkClient.within(event) == event)
    }
}
