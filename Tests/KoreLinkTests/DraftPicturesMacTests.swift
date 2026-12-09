import AppKit
import CryptoKit
import Foundation
import ImageIO
@testable import KoreUI
@testable import LinkProtocol
@testable import src
import Testing
import UniformTypeIdentifiers

@testable import KoreLink

/// D5 (owner, 2026-12-09: "if I have pasted in an image from my Mac, it should show up in my
/// phone's that chat composer as well"): on the Mac's link a local chat's composer pictures go to
/// a phone by their names (SHA-256), never their bytes; a phone's picture, uploaded once, lands in
/// the Mac's composer; a removal on either side goes on the other.
enum DraftPicturesKit {
    /// A noisy picture (it doesn't compress): about a megabyte as a PNG.
    static func picture(_ seed: UInt64, width: Int = 600, height: Int = 450) -> Data {
        var rng = seed
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let pixels = context.data!.bindMemory(to: UInt32.self, capacity: width * height)
        for i in 0..<(width * height) {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            pixels[i] = UInt32(truncatingIfNeeded: rng >> 32) | 0xFF00_0000
        }
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return out as Data
    }

    static func sha(_ data: Data) -> String { LinkUploads.hex(SHA256.hash(data: data)) }

    static func saved(_ data: Data, _ name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-d5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
}

extension LinkFeedTests {
    @Test func theMacsComposerPictureReachesAPhoneByItsNameNotItsBytes() throws {
        let source = CountingSource()
        let feed = LinkFeed(source: source, taps: false)
        let chat = try source.add()
        let phone = KeptClient()
        let client = phone.make()
        feed.attach(client)
        feed.tick()
        func last() -> (files: [DraftFile]?, rev: Int?, bytes: Int) {
            let message = phone.messages.last
            let bytes = (try? message?.encoded().count) ?? 0
            switch message {
            case .snapshot(_, _, let chats, _)?, .delta(_, _, let chats?, _, _, _)?: return (chats.first?.controls?.draftFiles, chats.first?.controls?.draftRev, bytes)
            default: return (nil, nil, bytes)
            }
        }
        let photo = DraftPicturesKit.picture(11)
        let url = try DraftPicturesKit.saved(photo, "pasted.png")
        // Pasted on the Mac, with a text file beside it (that stays on the Mac).
        chat.draft = "see"
        chat.attachments = [Attachment(url: url), Attachment(url: try DraftPicturesKit.saved(Data("notes".utf8), "notes.txt"))]
        feed.draftTyped(chat)
        feed.keepDrafts()
        feed.tick()
        let shown = last()
        #expect(shown.files?.map(\.sha256) == [DraftPicturesKit.sha(photo)] && shown.files?.first?.size == photo.count)
        #expect(shown.files?.first?.blob == nil)
        #expect(shown.rev == 1)
        // Its name, not its bytes: the whole delta is a sliver of the picture.
        #expect(shown.bytes * 100 < photo.count, "delta \(shown.bytes) B for a \(photo.count) B picture")
        // Removed on the Mac: the phone's list empties, the count moves.
        chat.attachments = chat.attachments.filter { $0.kind != .image }
        feed.draftTyped(chat)
        feed.keepDrafts()
        feed.tick()
        let removed = last()
        #expect(removed.files == nil && removed.rev == 2)
        print("D5 Mac: picture \(photo.count) B said to a phone in a \(shown.bytes) B delta; removal \(removed.bytes) B")
        feed.detach(client)
    }
}

extension MacNetTests {
    @Test func aPhonesPictureLandsInTheMacsComposerOnceAndGoesWhenRemoved() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-d5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let workspace = Workspace.forWindow(folder, restore: false)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        workspace.window = window
        defer { workspace.window = nil }
        let chat = try #require(workspace.startChatFromLink(provider: "claude"))
        chat.draft = "typed on the Mac"
        let id = chat.id.uuidString
        let pixel = Phone()
        try rig.allow(pixel)
        let phone = try rig.dial(pixel)
        await phone.next("attn.state")
        // Uploaded once, as the phone does: 48 KB a chunk.
        let photo = DraftPicturesKit.picture(12)
        let sha = DraftPicturesKit.sha(photo)
        phone.send(#"{"t":"blob.put.begin","uploadId":"u1","name":"photo.png","mime":"image/png","size":\#(photo.count),"sha256":"\#(sha)"}"#)
        var offset = 0
        var index = 0
        while offset < photo.count {
            let piece = photo[offset..<min(offset + LinkUploads.chunkMax, photo.count)]
            phone.send(#"{"t":"blob.put.chunk","uploadId":"u1","index":\#(index),"data":"\#(piece.base64EncodedString())"}"#)
            offset += piece.count
            index += 1
        }
        phone.send(#"{"t":"blob.put.end","uploadId":"u1"}"#)
        let put = await phone.next("result", id: "blob.put:u1")
        let blob = try #require(put["blobId"] as? String, "\(put)")
        // Its draft names it with its upload: the Mac's composer has it, its typing kept.
        let file = #"{"sha256":"\#(sha)","name":"photo.png","mime":"image/png","size":\#(photo.count)"#
        phone.send(#"{"t":"cmd","id":"d1","cmd":{"type":"chat.setDraft","chatId":"\#(id)","files":[\#(file),"blob":"\#(blob)"}]}}"#)
        let said = await phone.next("result", id: "d1")
        #expect(said["ok"] as? Bool == true, "\(said)")
        // Stops here when it didn't land: the reads below would wait for a picture that isn't there.
        try #require(chat.attachments.count == 1 && chat.draft == "typed on the Mac")
        #expect(chat.attachments.first.flatMap(DraftPictures.file)?.sha256 == sha)
        // Another phone shows it by its thumbnail, by its name.
        phone.send(#"{"t":"blob.get","id":"g1","chatId":"\#(id)","ref":"draft:\#(sha)","variant":"thumb","offset":0}"#)
        let thumb = await phone.next("blob.chunk", id: "g1")
        let thumbBytes = (thumb["data"] as? String).flatMap { Data(base64Encoded: $0) }?.count ?? 0
        #expect(thumbBytes > 0 && thumbBytes * 10 < photo.count, "thumbnail \(thumbBytes) B")
        // The same list again, without the upload: the Mac holds it, nothing changes.
        phone.send(#"{"t":"cmd","id":"d2","cmd":{"type":"chat.setDraft","chatId":"\#(id)","files":[\#(file)}]}}"#)
        #expect(await phone.next("result", id: "d2")["ok"] as? Bool == true)
        #expect(chat.attachments.count == 1)
        // A picture never uploaded: refused, the composer as it was.
        let other = String(repeating: "d", count: 64)
        phone.send(#"{"t":"cmd","id":"d3","cmd":{"type":"chat.setDraft","chatId":"\#(id)","files":[{"sha256":"\#(other)","name":"x.png","mime":"image/png","size":9}]}}"#)
        let missing = await phone.next("result", id: "d3")
        #expect(missing["ok"] as? Bool == false && chat.attachments.count == 1, "\(missing)")
        // Removed on the phone: gone from the Mac's composer, its typing kept.
        phone.send(#"{"t":"cmd","id":"d4","cmd":{"type":"chat.setDraft","chatId":"\#(id)","files":[]}}"#)
        #expect(await phone.next("result", id: "d4")["ok"] as? Bool == true)
        #expect(chat.attachments.isEmpty && chat.draft == "typed on the Mac")
    }
}
