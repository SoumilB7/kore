import Foundation
import KoreCore

// A box may be compromised: landed copies carry no escaping links, FIFOs, sockets or devices; all quarantined.
package enum BoxLanding {
    static let rsyncSafety = ["--safe-links", "--no-specials", "--no-devices"]

    @discardableResult package static func secure(_ path: String) -> [String] {
        let root = realPath(path)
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

    package static func quarantine(_ path: String) {
        #if os(macOS)
        var url = URL(fileURLWithPath: path)
        guard (try? url.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties == nil else { return }
        var values = URLResourceValues()
        values.quarantineProperties = ["LSQuarantineAgentName": "Kore", "LSQuarantineType": "LSQuarantineTypeOtherDownload"]
        try? url.setResourceValues(values)
        #endif
    }

    static func missingFolders(_ paths: [String], under root: URL) -> Set<String> {
        let tree = SyncTree(root: root)
        var missing: Set<String> = []
        for path in paths where tree.plain(path) {
            var folder = (path as NSString).deletingLastPathComponent
            while !folder.isEmpty, !missing.contains(folder) {
                var info = stat()
                guard lstat(tree.url(folder).path, &info) != 0 else { break }
                missing.insert(folder)
                folder = (folder as NSString).deletingLastPathComponent
            }
        }
        return missing
    }

    package static func quarantine(pulled paths: [String], folders: Set<String>, under root: URL) {
        let tree = SyncTree(root: root)
        func mark(_ path: String, _ kind: mode_t) {
            var info = stat()
            guard tree.plain(path), lstat(tree.url(path).path, &info) == 0, info.st_mode & S_IFMT == kind else { return }
            quarantine(tree.url(path).path)
        }
        for path in paths { mark(path, S_IFREG) }
        for folder in folders { mark(folder, S_IFDIR) }
    }

    package static func listed(_ list: URL) -> [String] {
        (FileBytes.read(list, cap: 64 << 20)).map { String(decoding: $0, as: UTF8.self).split(separator: "\n").map(String.init) } ?? []
    }

    package static func isQuarantined(_ path: String) -> Bool {
        #if os(macOS)
        return (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties != nil
        #else
        return false
        #endif
    }
}
