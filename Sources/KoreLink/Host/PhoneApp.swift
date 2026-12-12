import Foundation
import KoreCore

enum PhoneApp {
    package static let pieceSize = 512 * 1024

    nonisolated(unsafe) package static var folder: URL = KoreFolders.support.appendingPathComponent("phone-app", isDirectory: true)

    package static func file(_ part: String) -> String? {
        switch part {
        case "sums": "SHA256SUMS"
        case "sig": "SHA256SUMS.sig"
        case "apk": "kore.apk"
        default: nil
        }
    }

    package static func mime(_ part: String) -> String {
        part == "apk" ? "application/vnd.android.package-archive" : "application/octet-stream"
    }

    package static func piece(_ part: String, from offset: Int) -> (offset: Int, total: Int, data: Data)? {
        guard let name = file(part) else { return nil }
        let url = folder.appendingPathComponent(name)
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let start = min(max(offset, 0), size)
        guard (try? handle.seek(toOffset: UInt64(start))) != nil else { return nil }
        let data = (try? handle.read(upToCount: min(pieceSize, size - start))) ?? Data()
        return (start, size, data)
    }
}
