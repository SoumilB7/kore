import Foundation
import KoreCore

/// What lands on this Mac from a box is the box's to say, and a box can be compromised: a copy
/// brings no link that leads out of what was copied, no FIFO, socket or device, and everything
/// that comes is quarantined, so macOS checks it (Gatekeeper) before it opens as an app or a
/// script, as it does a download.
package enum BoxLanding {
    /// rsync's options for a copy that lands on this Mac: links that lead out of the tree, and
    /// special files, aren't made.
    package static let rsyncSafety = ["--safe-links", "--no-specials", "--no-devices"]

    /// Walks what landed at `path` (a file or a folder) with `lstat`, following nothing: a link
    /// that leads out of `path` and anything not a file, folder or link is removed; every file
    /// and folder left is quarantined. What was removed, relative to `path`. Blocking file IO.
    @discardableResult package static func secure(_ path: String) -> [String] {
        let root = realPath(path)
        // Compared as `standardizingPath` makes both (it drops /private from /private/var).
        let inside = (root as NSString).standardizingPath
        var removed: [String] = []
        func visit(_ at: String, _ relative: String) {
            var info = stat()
            guard lstat(at, &info) == 0 else { return }
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                quarantine(at)
            case S_IFDIR:
                quarantine(at)
                for name in (try? FileManager.default.contentsOfDirectory(atPath: at)) ?? [] {
                    visit(at + "/" + name, relative.isEmpty ? name : relative + "/" + name)
                }
            case S_IFLNK:
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: at) else { return }
                let from = (at as NSString).deletingLastPathComponent
                let lands = target.hasPrefix("/") ? (target as NSString).standardizingPath : ((from + "/" + target) as NSString).standardizingPath
                if lands != inside, !lands.hasPrefix(inside + "/") {
                    try? FileManager.default.removeItem(atPath: at)
                    removed.append(relative.isEmpty ? (at as NSString).lastPathComponent : relative)
                }
            default:
                try? FileManager.default.removeItem(atPath: at)
                removed.append(relative.isEmpty ? (at as NSString).lastPathComponent : relative)
            }
        }
        visit(root, "")
        return removed
    }

    /// Marks `path` as having come from elsewhere (`com.apple.quarantine`), as a browser marks a
    /// download; a mark already there is kept.
    package static func quarantine(_ path: String) {
        #if os(macOS)
        var url = URL(fileURLWithPath: path)
        guard (try? url.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties == nil else { return }
        var values = URLResourceValues()
        values.quarantineProperties = ["LSQuarantineAgentName": "Kore", "LSQuarantineType": "LSQuarantineTypeOtherDownload"]
        try? url.setResourceValues(values)
        #endif
    }

    /// The file's quarantine mark is there (for tests).
    package static func isQuarantined(_ path: String) -> Bool {
        #if os(macOS)
        return (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties != nil
        #else
        return false
        #endif
    }
}
