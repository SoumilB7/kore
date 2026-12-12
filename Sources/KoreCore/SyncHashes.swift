import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

package enum SyncHash {
    package static let cap: Int64 = 256 * 1024 * 1024

    package static func file(_ url: URL, cap: Int64 = cap) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            total += Int64(chunk.count)
            if total > cap { return nil }
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize()).base64EncodedString()
    }

    static func of(_ text: String) -> String { Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString() }
}

package final class SyncHashCache: @unchecked Sendable {
    private struct Known {
        var size: Int64
        var nanos: Int64
        var inode: UInt64
        var hash: String
    }

    private let lock = NSLock()
    private var known: [String: Known] = [:]
    private var reads = 0

    package init() {}

    package var hashed: Int { lock.withLock { reads } }

    package func stat(_ tree: SyncTree, _ path: String) -> SyncStat? {
        guard let (stat, inode, nanos) = tree.identity(path) else {
            forget(path)
            return nil
        }
        if let had = lock.withLock({ known[path] }), had.size == stat.size, had.nanos == nanos, had.inode == inode {
            return SyncStat(size: stat.size, mtime: stat.mtime, hash: had.hash)
        }
        guard let hash = SyncHash.file(tree.url(path)) else { return stat }
        lock.withLock {
            known[path] = Known(size: stat.size, nanos: nanos, inode: inode, hash: hash)
            reads += 1
        }
        return SyncStat(size: stat.size, mtime: stat.mtime, hash: hash)
    }

    package func forget(_ path: String) { _ = lock.withLock { known.removeValue(forKey: path) } }
}

package final class SyncFolders: @unchecked Sendable {
    private final class Folder {
        var files: [String: SyncStat] = [:]
        var subs: Set<String> = []
        var digest: String?
    }

    package struct Listing: Sendable, Equatable {
        package var files: [String: SyncStat]
        package var folders: [String: String]

        package init(files: [String: SyncStat], folders: [String: String]) {
            self.files = files
            self.folders = folders
        }
    }

    private var folders: [String: Folder] = ["": Folder()]
    package private(set) var count = 0

    package init() {}

    package convenience init(_ entries: some Sequence<(String, SyncStat)>) {
        self.init()
        for (path, stat) in entries { set(path, stat) }
    }

    package var root: String { digest("")! }

    package static func parent(_ path: String) -> (folder: String, name: String) {
        guard let slash = path.lastIndex(of: "/") else { return ("", path) }
        return (String(path[..<slash]), String(path[path.index(after: slash)...]))
    }

    package func file(_ path: String) -> SyncStat? {
        let (folder, name) = Self.parent(path)
        return folders[folder]?.files[name]
    }

    package func set(_ path: String, _ stat: SyncStat?) {
        let (folder, name) = Self.parent(path)
        if let stat {
            let into = make(folder)
            if into.files.updateValue(stat, forKey: name) == nil { count += 1 }
            dirty(folder)
        } else {
            guard let from = folders[folder], from.files.removeValue(forKey: name) != nil else { return }
            count -= 1
            dirty(folder)
            prune(folder)
        }
    }

    package func remove(_ path: String) {
        if file(path) != nil { return set(path, nil) }
        guard !path.isEmpty, folders[path] != nil else { return }
        let inside = path + "/"
        for key in Array(folders.keys) where key == path || key.hasPrefix(inside) {
            count -= folders[key]?.files.count ?? 0
            folders[key] = nil
        }
        let (parent, name) = Self.parent(path)
        folders[parent]?.subs.remove(name)
        dirty(parent)
        prune(parent)
    }

    package func digest(_ folder: String) -> String? {
        guard let node = folders[folder] else { return nil }
        if let digest = node.digest { return digest }
        var text = ""
        for name in node.files.keys.sorted(by: Self.before) {
            let stat = node.files[name]!
            text += "f\t\(name)\t\(stat.size)\t\(stat.hash ?? "m\(stat.mtime)")\n"
        }
        for name in node.subs.sorted(by: Self.before) {
            text += "d\t\(name)\t\(digest(folder.isEmpty ? name : folder + "/" + name) ?? "")\n"
        }
        let digest = SyncHash.of(text)
        node.digest = digest
        return digest
    }

    package func listing(_ folder: String) -> Listing? {
        guard let node = folders[folder] else { return nil }
        var subs: [String: String] = [:]
        for name in node.subs { subs[name] = digest(folder.isEmpty ? name : folder + "/" + name) }
        return Listing(files: node.files, folders: subs)
    }

    private static func before(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }

    private func make(_ folder: String) -> Folder {
        if let node = folders[folder] { return node }
        let node = Folder()
        folders[folder] = node
        let (parent, name) = Self.parent(folder)
        make(parent).subs.insert(name)
        dirty(parent)
        return node
    }

    private func dirty(_ folder: String) {
        var at: String? = folder
        while let path = at, let node = folders[path] {
            if node.digest == nil, path != folder { return }
            node.digest = nil
            at = path.isEmpty ? nil : Self.parent(path).folder
        }
    }

    private func prune(_ folder: String) {
        var path = folder
        while !path.isEmpty, let node = folders[path], node.files.isEmpty, node.subs.isEmpty {
            folders[path] = nil
            let (parent, name) = Self.parent(path)
            folders[parent]?.subs.remove(name)
            dirty(parent)
            path = parent
        }
    }
}
