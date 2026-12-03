import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol

/// A box chat's attachment past the picture cap: no thumbnail is made from it, and it isn't
/// read (it's mapped only up to `FileCap.image`).
@Suite("a multi-GB attachment on the box", .serialized)
struct HostBigFileTests {
    @Test func aThumbnailOfAHugeFileIsRefusedWithoutReadingIt() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-big-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("scan.png")
        FileManager.default.createFile(atPath: url.path, contents: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 3 << 30)
        try handle.close()
        for variant in [LinkMessage.Variant.thumb, .full] {
            guard case .failure(let failure) = HostBlobs.read(path: url.path, bytes: nil, kind: .image, variant: variant) else {
                Issue.record("\(variant) of a 3 GB file was read")
                continue
            }
            #expect(failure.code == (variant == .thumb ? .badType : .tooLarge))
        }
    }
}
