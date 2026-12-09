#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import ImageIO
@testable import KoreCore
import KoreTrust
import Testing
import UniformTypeIdentifiers

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// D5 (owner, 2026-12-09: "if I have pasted in an image from my Mac, it should show up in my
/// phone's that chat composer as well"): a box chat's shared draft carries its pictures by their
/// bytes' SHA-256. Each crosses the link once: a phone's goes up once, a Mac's picture the box holds
/// is never sent back to it, and another device reads only its thumbnail. A removal anywhere goes
/// everywhere.
@Suite("kore-host, a draft's pictures", .serialized)
@MainActor
struct DraftPicturesBoxTests {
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

    static func named(_ data: Data, _ name: String, blob: String? = nil) -> DraftFile {
        DraftFile(sha256: LinkUploads.hex(SHA256.hash(data: data)), name: name, mime: "image/png", size: data.count, blob: blob)
    }

    func rig(control: GrantControl = .act) throws -> (HostRig, Grant, HostChat) {
        let rig = try HostRig()
        rig.host.sessionEnv["HOME"] = rig.root.path
        try rig.host.start()
        rig.host.services.backend = { _, _ in StreamStandIn() }
        let grant = try GrantStore(rig.paths.grants).allow("phone", control: control, socket: rig.paths.socket)
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        return (rig, grant, hc)
    }

    func result(_ client: StreamClient, _ id: String) async throws -> LinkMessage.Result {
        var found: LinkMessage.Result?
        try await until {
            found = client.frames.lazy.compactMap { data -> LinkMessage.Result? in
                guard case .result(let r)? = try? LinkMessage.decode(data), r.id == id else { return nil }
                return r
            }.first
            return found != nil
        }
        return found!
    }

    /// Uploads `data` as a phone does, 48 KB a chunk; the bytes it puts on the link, and the blob.
    func upload(_ client: StreamClient, _ id: String, _ data: Data) async throws -> (blob: String?, bytes: Int) {
        var messages: [LinkMessage] = [.blobPutBegin(uploadId: id, name: "photo.png", mime: "image/png", size: data.count, sha256: LinkUploads.hex(SHA256.hash(data: data)))]
        var index = 0
        var offset = 0
        while offset < data.count {
            let piece = data[offset..<min(offset + LinkUploads.chunkMax, data.count)]
            messages.append(.blobPutChunk(uploadId: id, index: index, data: piece.base64EncodedString()))
            index += 1
            offset += piece.count
        }
        messages.append(.blobPutEnd(uploadId: id))
        var bytes = 0
        for message in messages {
            bytes += try message.encoded().count
            client.socket.send(message)
        }
        return (try await result(client, "blob.put:" + id).blobId, bytes)
    }

    /// A phone's `chat.setDraft` with pictures only: its result, and its bytes on the link.
    func setDraft(_ client: StreamClient, _ id: String, _ hc: HostChat, _ files: [DraftFile]) async throws -> (LinkMessage.Result, Int) {
        let message = LinkMessage.cmd(id: id, .control(.chatSetDraft, ControlArgs(chatId: hc.id, files: files)))
        let bytes = try message.encoded().count
        client.socket.send(message)
        return (try await result(client, id), bytes)
    }

    /// `blob.get` whole, a piece at a time: its bytes, and the link's bytes for them.
    func read(_ client: StreamClient, _ id: String, _ hc: HostChat, _ ref: String, _ variant: LinkMessage.Variant) async throws -> (Data?, Int) {
        var data = Data()
        var wire = 0
        var piece = 0
        while true {
            let ask = "\(id).\(piece)"
            client.socket.send(.blobGet(id: ask, chatId: hc.id, ref: ref, variant: variant, offset: data.count))
            var got: Data?
            try await until {
                got = client.frames.first { frame in
                    switch try? LinkMessage.decode(frame) {
                    case .blobChunk(let to, _, _, _, _)?: to == ask
                    case .result(let r)?: r.id == ask
                    default: false
                    }
                }
                return got != nil
            }
            wire += got!.count
            guard case .blobChunk(_, _, _, let total, let base64)? = try? LinkMessage.decode(got!), let bytes = Data(base64Encoded: base64) else { return (nil, wire) }
            data.append(bytes)
            piece += 1
            if data.count >= total || bytes.isEmpty { return (data, wire) }
        }
    }

    @Test func aPhonesPictureGoesUpOnceAndIsTheDraftsEverywhereUntilRemoved() async throws {
        let (rig, grant, hc) = try rig()
        defer { rig.finish() }
        let client = try await StreamClient(rig, grant: grant)
        let photo = Self.picture(1)
        // Typed on the Mac before: a change to the pictures alone leaves the text.
        hc.setDraft("look at this")
        let up = try await upload(client, "u1", photo)
        let blob = try #require(up.blob)
        let (said, saidBytes) = try await setDraft(client, "d1", hc, [Self.named(photo, "photo.png", blob: blob)])
        #expect(said.ok, "\(said)")
        let file = Self.named(photo, "photo.png")
        #expect(hc.record.draftFiles == [file] && hc.record.draft == "look at this")
        #expect(FileManager.default.contents(atPath: rig.host.draftURL(file.sha256).path) == photo)
        // Every client's controls name it (no bytes).
        #expect(HostMeta.controls(hc).draftFiles == [file])
        // A second picture: the first goes by its name only, the box holding it.
        let second = Self.picture(2)
        let up2 = try await upload(client, "u2", second)
        let (again, againBytes) = try await setDraft(client, "d2", hc, [file, Self.named(second, "second.png", blob: up2.blob)])
        #expect(again.ok, "\(again)")
        #expect(hc.record.draftFiles?.count == 2)
        // Another device shows it by its thumbnail: a sliver of the picture.
        let (thumb, thumbWire) = try await read(client, "g1", hc, DraftFile.ref(file.sha256), .thumb)
        #expect(thumb.map { LinkUploads.sniff($0) == .image } == true)
        #expect(thumbWire * 10 < photo.count, "thumbnail \(thumbWire) B for a \(photo.count) B picture")
        // Removed on one device: gone from the draft, and its bytes from the box.
        let (removed, removedBytes) = try await setDraft(client, "d3", hc, [Self.named(second, "second.png")])
        #expect(removed.ok)
        #expect(hc.record.draftFiles?.map(\.sha256) == [Self.named(second, "x").sha256])
        #expect(!FileManager.default.fileExists(atPath: rig.host.draftURL(file.sha256).path))
        let (refused, _) = try await read(client, "g2", hc, DraftFile.ref(file.sha256), .thumb)
        #expect(refused == nil)
        print("D5 box: picture \(photo.count) B up once in \(up.bytes) B; said \(saidBytes) B, by name \(againBytes) B, removal \(removedBytes) B; thumbnail \(thumbWire) B")
        #expect(againBytes < 1_000 && removedBytes < 500)
    }

    @Test func aPictureTheBoxDoesntHoldIsRefusedAndNothingChanges() async throws {
        let (rig, grant, hc) = try rig()
        defer { rig.finish() }
        let client = try await StreamClient(rig, grant: grant)
        let photo = Self.picture(3)
        // Not uploaded: refused, the draft as it was.
        let (missing, _) = try await setDraft(client, "d1", hc, [Self.named(photo, "photo.png")])
        #expect(!missing.ok && missing.code == .goneBlob && hc.record.draftFiles == nil)
        // Uploaded, but named by other bytes: refused.
        let up = try await upload(client, "u1", photo)
        let wrong = DraftFile(sha256: String(repeating: "a", count: 64), name: "photo.png", mime: "image/png", size: photo.count, blob: up.blob)
        let (lied, _) = try await setDraft(client, "d2", hc, [wrong])
        #expect(!lied.ok && lied.code == .badHash && hc.record.draftFiles == nil)
        // Not a picture: the policy refuses it.
        let text = DraftFile(sha256: Self.named(photo, "x").sha256, name: "notes.txt", mime: "text/plain", size: 10, blob: up.blob)
        let (plain, _) = try await setDraft(client, "d3", hc, [text])
        #expect(!plain.ok && plain.code == .invalid)
        // Another device's upload id names nothing here.
        let other = try GrantStore(rig.paths.grants).allow("other", control: .act, socket: rig.paths.socket)
        let elsewhere = try await StreamClient(rig, grant: other)
        let theirs = try await upload(elsewhere, "u9", photo)
        let (borrowed, _) = try await setDraft(client, "d4", hc, [Self.named(photo, "photo.png", blob: theirs.blob)])
        #expect(!borrowed.ok && borrowed.code == .goneBlob)
    }

    @Test func aMessageNamesTheDraftsPictureAndTheMacsCallKeepsIt() async throws {
        let (rig, grant, hc) = try rig(control: .full)
        defer { rig.finish() }
        let client = try await StreamClient(rig, grant: grant)
        let photo = Self.picture(4)
        let up = try await upload(client, "u1", photo)
        // A Mac's call (`setDraftFiles`), as its composer's picture changes.
        let set = try await client.call(hc.id, .setDraftFiles([Self.named(photo, "photo.png", blob: up.blob)]))
        #expect(set.ok && set.value?.bool == true, "\(set)")
        let file = Self.named(photo, "photo.png")
        let same = try await client.call(hc.id, .setDraftFiles([file]))
        #expect(same.ok && same.value?.bool == false)
        // A phone's message names it by its hash: the turn reads the box's copy, nothing uploaded.
        var standIn: StreamStandIn?
        rig.host.services.backend = { _, _ in
            let made = StreamStandIn()
            standIn = made
            return made
        }
        client.socket.send(.cmd(id: "s1", .send(chatId: hc.id, text: "this one", blobs: [DraftFile.ref(file.sha256)])))
        #expect(try await result(client, "s1").ok)
        try await until { standIn?.files.isEmpty == false }
        #expect(try Data(contentsOf: try #require(standIn?.files.first?.url)) == photo)
        // One the draft doesn't hold isn't anything.
        client.socket.send(.cmd(id: "s2", .send(chatId: hc.id, text: "x", blobs: [DraftFile.ref(String(repeating: "b", count: 64))])))
        #expect(try await result(client, "s2").code == .goneBlob)
        // Its welcome says it keeps a draft's pictures.
        #expect(client.frames.contains { frame in
            if case .welcome(let w)? = try? LinkMessage.decode(frame) { return w.caps.contains(DraftFile.cap) }
            return false
        })
    }

    @Test func aDraftFilesCallAndItsLimitsCodeAsTheyShould() throws {
        let file = DraftFile(sha256: String(repeating: "c", count: 64), name: "a.png", mime: "image/png", size: 5, blob: "b1")
        let data = try JSONEncoder().encode(ChatCommand.setDraftFiles([file]))
        let back = try JSONDecoder().decode(ChatCommand.self, from: data)
        guard case .setDraftFiles(let got) = back else { Issue.record("not setDraftFiles: \(back)"); return }
        #expect(got == [file])
        #expect(ChatCommand.tags.contains("setDraftFiles"))
        let eleven = (0..<11).map { DraftFile(sha256: String(format: "%064x", $0), name: "p\($0).png", mime: "image/png", size: 1) }
        #expect(DraftFile.refusal(eleven) != nil)
        #expect(DraftFile.refusal([file, file]) != nil)
        #expect(DraftFile.refusal([DraftFile(sha256: file.sha256, name: "a.png", mime: "image/png", size: DraftFile.sizeMax + 1)]) != nil)
        #expect(DraftFile.sha(ofRef: DraftFile.ref(file.sha256)) == file.sha256 && DraftFile.sha(ofRef: "x/0") == nil)
    }
}
