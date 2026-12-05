import Foundation
import KoreCore
import Testing
import zlib

@testable import KoreHost
@testable import KoreLink
@testable import LinkProtocol

/// A grayscale PNG `side` × `side` of zeros: a few hundred KB that says it's `side`² pixels (a
/// decompression bomb), made a row at a time.
private func bombPNG(side: Int) -> Data {
    func chunk(_ type: String, _ body: Data) -> Data {
        var out = Data()
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { out.append(contentsOf: $0) }
        let typed = Data(type.utf8) + body
        out.append(typed)
        let crc = typed.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) }
        withUnsafeBytes(of: crc.bigEndian) { out.append(contentsOf: $0) }
        return out
    }
    var header = Data()
    withUnsafeBytes(of: UInt32(side).bigEndian) { header.append(contentsOf: $0) }
    withUnsafeBytes(of: UInt32(side).bigEndian) { header.append(contentsOf: $0) }
    header.append(contentsOf: [8, 0, 0, 0, 0])  // 8-bit grayscale
    var stream = z_stream()
    deflateInit_(&stream, Z_BEST_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    var row = [UInt8](repeating: 0, count: side + 1)
    var out = [UInt8](repeating: 0, count: 1 << 16)
    var compressed = Data()
    for index in 0..<side {
        let flush = index == side - 1 ? Z_FINISH : Z_NO_FLUSH
        row.withUnsafeMutableBufferPointer { input in
            stream.next_in = input.baseAddress
            stream.avail_in = uInt(input.count)
            repeat {
                out.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    deflate(&stream, flush)
                    compressed.append(buffer.baseAddress!, count: buffer.count - Int(stream.avail_out))
                }
            } while stream.avail_out == 0 || (flush == Z_FINISH && stream.avail_in > 0)
        }
    }
    deflateEnd(&stream)
    return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + chunk("IHDR", header) + chunk("IDAT", compressed) + chunk("IEND", Data())
}

private func footprintPeak() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? UInt64(info.ledger_phys_footprint_peak) : 0
}

/// `blob.get` from a phone, on a Mac (`LinkFiles`) and a box (`HostBlobs`): a picture that says
/// it's 144 megapixels gets no thumbnail and isn't decoded or sent whole for the phone to decode;
/// a 3 GB file behind a small-looking link isn't read (audit M7, M8, M9, M11).
@Suite("blob.get past its limits", .serialized)
struct BlobBigFileTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-blob-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    @Test func aBombGetsNoThumbnailAndIsNotDecoded() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let bomb = folder.appendingPathComponent("bomb.png")
        try bombPNG(side: 12_000).write(to: bomb)
        let before = footprintPeak()
        let start = ContinuousClock.now
        let mac = LinkFiles.load(url: bomb, data: nil, image: true, variant: .thumb)
        let box = HostBlobs.read(path: bomb.path, bytes: nil, kind: .image, variant: .thumb)
        let took = ContinuousClock.now - start
        let rise = footprintPeak() - before
        for read in [mac, box] {
            guard case .failure(let failure) = read else {
                Issue.record("a thumbnail went out for a 144 MP picture")
                continue
            }
            #expect(failure.code == .badType)
        }
        // Decoding 144 MP is about a second and 144 MB; reading its size is nothing.
        #expect(took < .milliseconds(300))
        #expect(rise < 50 << 20)
    }

    @Test func aSmallLookingLinkToAHugeFileIsNotRead() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let huge = folder.appendingPathComponent("huge.bin")
        FileManager.default.createFile(atPath: huge.path, contents: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: 3 << 30)
        try handle.close()
        let link = folder.appendingPathComponent("small.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: huge)
        let before = footprintPeak()
        for variant in [LinkMessage.Variant.thumb, .full] {
            guard case .failure = LinkFiles.load(url: link, data: nil, image: true, variant: variant) else {
                Issue.record("\(variant) of a 3 GB file was sent")
                continue
            }
        }
        #expect(footprintPeak() - before < 100 << 20)
    }
}
