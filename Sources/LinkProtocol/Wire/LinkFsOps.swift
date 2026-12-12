import Foundation
import KoreCore

package enum LinkFsOps {
    package static let cap = "fsOps2"
    package static let applyMax = 2000
    package static let applyBytes = 160 * 1024
    package static let findMax = 20_000
    package static let findBytes = 768 * 1024

    package static func plainRelative(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/"), path.utf8.count <= LinkFiles.pathMax else { return false }
        guard !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    package static func isLanding(_ name: String) -> Bool { SyncPath.isLanding(name) }
}
