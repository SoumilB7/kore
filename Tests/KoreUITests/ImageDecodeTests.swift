import AppKit
import Compression
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import KoreUI
@testable import src

@Suite("Pictures decoded only as big as they're shown")
struct ImageDecodeTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-decode-\(UUID().uuidString)")

    /// A grey PNG of `side` × `side` zero pixels (a decompression bomb when large): tiny on disk.
    static func bomb(side: Int) -> Data {
        func be32(_ v: UInt32) -> Data { Data([UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }
        let table: [UInt32] = (0..<256).map { n in (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 } }
        func chunk(_ type: String, _ data: Data) -> Data {
            let body = Data(type.utf8) + data
            return be32(UInt32(data.count)) + body + be32(~body.reduce(UInt32.max) { table[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) })
        }
        // Deflated a row at a time, so making it never holds the pixels.
        let row = Data(count: side + 1)
        var deflated = Data()
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        _ = compression_stream_init(stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB)
        defer { compression_stream_destroy(stream) }
        let out = UnsafeMutablePointer<UInt8>.allocate(capacity: 1 << 16)
        defer { out.deallocate() }
        row.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            for y in 0..<side {
                stream.pointee.src_ptr = base
                stream.pointee.src_size = row.count
                let last = y == side - 1
                while true {
                    stream.pointee.dst_ptr = out
                    stream.pointee.dst_size = 1 << 16
                    let status = compression_stream_process(stream, last ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    deflated.append(out, count: (1 << 16) - stream.pointee.dst_size)
                    if last ? status == COMPRESSION_STATUS_END : stream.pointee.src_size == 0 { break }
                }
            }
        }
        let total = UInt64(side) * UInt64(side + 1)
        let idat = Data([0x78, 0x9C]) + deflated + be32(UInt32(total % 65521) << 16 | 1)
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + chunk("IHDR", be32(UInt32(side)) + be32(UInt32(side)) + Data([8, 0, 0, 0, 0]))
            + chunk("IDAT", idat) + chunk("IEND", Data())
    }

    /// A `width` × `height` JPEG, EXIF-turned by `orientation`.
    static func jpeg(width: Int, height: Int, orientation: Int) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        CGImageDestinationFinalize(destination)
        return out as Data
    }

    @Test func sizeFromTheHeaderAlone() throws {
        let data = Self.bomb(side: 6000)
        #expect(data.count < 200_000)
        let source = try #require(ImageDecode.source(data))
        #expect(ImageDecode.pixels(source) == CGSize(width: 6000, height: 6000))
    }

    @Test func sidesStayWithinTheCap() {
        #expect(ImageDecode.side(1024, of: CGSize(width: 6000, height: 6000)) == 1024)
        // 20000² asks 400 MP: whole, it's held to 50 MP.
        #expect(ImageDecode.side(20000, of: CGSize(width: 20000, height: 20000)) == 7071)
        #expect(ImageDecode.side(65535, of: CGSize(width: 65535, height: 65535)) == 7071)
        // Never past what it has.
        #expect(ImageDecode.side(99999, of: CGSize(width: 100, height: 50)) == 100)
        // A long strip: its long side within the cap's area.
        #expect(ImageDecode.side(100_000, of: CGSize(width: 100_000, height: 1000)) == 70710)
    }

    @Test func aBombDecodesAtTheSizeAsked() throws {
        let picture = try #require(Picture(data: Self.bomb(side: 6000)))
        let image = try #require(picture.image(side: 1024))
        let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(max(cg.width, cg.height) == 1024)
        // Drawn at its whole size in points, so layout and zoom are as for the whole picture.
        #expect(image.size == NSSize(width: 6000, height: 6000))
    }

    @Test func zoomAsksInPowersOfTwo() throws {
        let picture = try #require(Picture(data: Self.bomb(side: 6000)))
        #expect(picture.side(showing: 1000, backing: 2) == 2048)
        #expect(picture.side(showing: 1100, backing: 2) == 4096)
        #expect(picture.side(showing: 10, backing: 2) == 256)
        // Past its own pixels: its own.
        #expect(picture.side(showing: 6000, backing: 2) == 6000)
        #expect(picture.fullSide == 6000)
    }

    @Test func turnedPhotosAreMeasuredUpright() throws {
        let picture = try #require(Picture(data: Self.jpeg(width: 40, height: 20, orientation: 6)))
        #expect(picture.pixels == CGSize(width: 20, height: 40))
        let cg = try #require(picture.image(side: 40)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(cg.width == 20 && cg.height == 40)
    }

    @Test func retinaFilesKeepTheirScale() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("icon@2x.jpg")
        try Self.jpeg(width: 64, height: 32, orientation: 1).write(to: url)
        let picture = try #require(Picture(url: url))
        #expect(picture.size == NSSize(width: 32, height: 16))
    }

    @Test @MainActor func copyingABombPutsItsBytesWithoutDecoding() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("bomb.png")
        let data = Self.bomb(side: 8000)
        try data.write(to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(await MediaMenu.copyImage(.init(url: url), to: board))
        #expect(board.data(forType: .png) == data)
        // 64 MP is past the cap: no TIFF made of it (the item offers the PNG's bytes alone).
        #expect(board.pasteboardItems?.first?.types == [.png])
    }

    @Test @MainActor func copyingAPictureAddsTIFF() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("photo.jpg")
        let data = Self.jpeg(width: 64, height: 32, orientation: 1)
        try data.write(to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(await MediaMenu.copyImage(.init(url: url), to: board))
        #expect(board.data(forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier)) == data)
        #expect(board.data(forType: .tiff) != nil)
        #expect(board.canReadObject(forClasses: [NSImage.self], options: nil))
    }

    @Test @MainActor func copyingAHugeSVGDrawsItCapped() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("huge.svg")
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="10000" height="10000"><rect width="10000" height="10000" fill="red"/></svg>"#
        try Data(svg.utf8).write(to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        // Measured as its own work, not the machine's: memory as the footprint's rise while the
        // copy runs (drawn at the 50 MP cap alone, it rose 960 MB), and the drawing
        // as this thread's CPU time (another suite's work or a busy machine doesn't count). A try
        // another suite's spike spoiled is tried again, at most three times.
        var best = (rise: UInt64.max, cpu: Double.infinity)
        for _ in 0..<3 {
            let (copied, rise) = await footprintRise { await MediaMenu.copyImage(.init(url: url), to: board) }
            #expect(copied)
            let before = threadCPU()
            let drawn = ImageDecode.svg(Data(svg.utf8), side: 2048)?.tiffRepresentation
            let cpu = threadCPU() - before
            #expect(drawn != nil)
            best = (min(best.rise, rise), min(best.cpu, cpu))
            if best.rise < 150 << 20, best.cpu < 0.1 { break }
        }
        print("SVGCOPY 10000² SVG: draw CPU \(Int(best.cpu * 1000)) ms, copy +\(best.rise >> 20) MB")
        #expect(best.rise < 150 << 20)
        // Capped it draws in about 15 ms; at the 50 MP cap alone, about 260 ms.
        #expect(best.cpu < 0.1)
        #expect(board.data(forType: NSPasteboard.PasteboardType(UTType.svg.identifier)) == Data(svg.utf8))
        let rep = try #require(board.data(forType: .tiff).flatMap(NSBitmapImageRep.init(data:)))
        #expect(rep.pixelsWide == 2048 && rep.pixelsHigh == 2048)
    }

    @Test @MainActor func theViewerOpensWithoutDecodingOnMain() throws {
        let attachment = src.Attachment(name: "Image", kind: .image, imageData: Self.bomb(side: 6000))
        let editor = try #require(ImageEditor(attachment, pending: false))
        // A blank of its size until it's decoded for the view, off the main actor.
        #expect(editor.image.size == NSSize(width: 6000, height: 6000))
        #expect(editor.image.representations.isEmpty)
    }
}
