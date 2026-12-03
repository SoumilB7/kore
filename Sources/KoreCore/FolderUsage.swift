import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A folder's Info (the owner, 2026-12-04: "the ability to see its size"): its size on disk,
/// what it holds, where the space goes and when anything in it last changed. Counted off the
/// main thread, the Mac's on the Mac and a box's on the box (`fs.usage`), as it goes.
public struct FolderUsage: Codable, Sendable, Equatable {
    /// One of the folder's own entries, with everything inside it.
    public struct Item: Codable, Sendable, Equatable {
        public var name: String
        public var bytes: Int64
        public var folder: Bool

        public init(name: String, bytes: Int64, folder: Bool) {
            self.name = name
            self.bytes = bytes
            self.folder = folder
        }
    }

    /// Bytes on disk (allocated blocks), the folder itself included.
    public var bytes: Int64 = 0
    /// What it holds, at any depth: files (anything not a folder) and folders.
    public var files = 0
    public var folders = 0
    /// Its biggest entries, biggest first (`FolderCount.biggestShown`).
    public var biggest: [Item] = []
    /// The newest change to anything in it, the folder included (ms since 1970).
    public var modified: Int64?
    /// Counting has ended.
    public var done = false
    /// It ended at the limit (`FolderCounting.limit`): the numbers are "at least".
    public var limited = false

    public init(bytes: Int64 = 0, files: Int = 0, folders: Int = 0, biggest: [Item] = [], modified: Int64? = nil, done: Bool = false, limited: Bool = false) {
        self.bytes = bytes
        self.files = files
        self.folders = folders
        self.biggest = biggest
        self.modified = modified
        self.done = done
        self.limited = limited
    }
}

/// One thing a walk found under the folder.
public struct FolderWalkEntry: Sendable, Equatable {
    /// The folder's own entry it is in (or is): nil for the folder itself.
    public var top: String?
    /// It is that entry itself (not something inside it).
    public var isTop: Bool
    public var isFolder: Bool
    /// Bytes on disk.
    public var bytes: Int64
    /// Its last change, ms since 1970.
    public var modified: Int64?

    public init(top: String?, isTop: Bool = false, isFolder: Bool, bytes: Int64, modified: Int64? = nil) {
        self.top = top
        self.isTop = isTop
        self.isFolder = isFolder
        self.bytes = bytes
        self.modified = modified
    }
}

/// What a count reads, one entry at a time: the disk (`DiskWalk`), or a test's list.
public protocol FolderWalkSource {
    mutating func next() -> FolderWalkEntry?
}

/// The running totals of a count.
public struct FolderCount: Sendable {
    /// How many of the folder's biggest entries the Info shows.
    public static let biggestShown = 3

    private var usage = FolderUsage()
    private var tops: [String: (bytes: Int64, folder: Bool)] = [:]

    public init() {}

    public mutating func add(_ entry: FolderWalkEntry) {
        usage.bytes += entry.bytes
        if let modified = entry.modified, modified > (usage.modified ?? .min) { usage.modified = modified }
        guard let top = entry.top else { return }
        if entry.isFolder { usage.folders += 1 } else { usage.files += 1 }
        var total = tops[top] ?? (0, false)
        total.bytes += entry.bytes
        if entry.isTop { total.folder = entry.isFolder }
        tops[top] = total
    }

    /// The totals now, the biggest entries worked out (ties by name).
    public func snapshot(done: Bool = false, limited: Bool = false) -> FolderUsage {
        var shown = usage
        shown.biggest = tops.map { FolderUsage.Item(name: $0.key, bytes: $0.value.bytes, folder: $0.value.folder) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
            .prefix(Self.biggestShown).map { $0 }
        shown.done = done
        shown.limited = limited
        return shown
    }
}

/// A folder counted: in the caller's thread (never the main one), at most `limit` entries, a
/// snapshot to `progress` every `every` of them, stopped as soon as `cancelled` says.
public enum FolderCounting {
    /// Past this many entries (a home folder, node_modules on node_modules) the count stops
    /// and says "at least".
    public static let limit = 400_000
    /// Entries between two snapshots.
    public static let every = 2_000

    /// The whole count; nil when it was cancelled.
    public static func run<Source: FolderWalkSource>(
        _ source: inout Source, limit: Int = limit, every: Int = every,
        cancelled: () -> Bool, progress: (FolderUsage) -> Void
    ) -> FolderUsage? {
        var count = FolderCount()
        var seen = 0
        while let entry = source.next() {
            if cancelled() { return nil }
            if seen >= limit { return count.snapshot(done: true, limited: true) }
            count.add(entry)
            seen += 1
            if seen % max(1, every) == 0 { progress(count.snapshot()) }
        }
        if cancelled() { return nil }
        return count.snapshot(done: true)
    }

    /// `path` counted on this machine's disk (`DiskWalk`); nil when it isn't a folder or the
    /// count was cancelled.
    public static func disk(_ path: String, limit: Int = limit, every: Int = every, cancelled: () -> Bool, progress: (FolderUsage) -> Void) -> FolderUsage? {
        guard var walk = DiskWalk(path) else { return nil }
        return run(&walk, limit: limit, every: every, cancelled: cancelled, progress: progress)
    }
}

/// A folder read from disk for its Info: links are never followed (a link counts as itself),
/// nothing on another volume is entered (a mount inside it is left out), and a file with
/// several hard links here counts once. What can't be read is passed over.
public struct DiskWalk: FolderWalkSource {
    private struct FileID: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    private let device: UInt64
    private var folders: [(path: String, top: String?)]
    private var found: [FolderWalkEntry] = []
    private var linked: Set<FileID> = []

    /// Nil when `path` isn't a folder (a link to one included).
    public init?(_ path: String) {
        guard let info = Self.look(path), info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return nil }
        device = Self.device(info)
        folders = [(path, nil)]
        found = [Self.entry(info, top: nil, isTop: false, isFolder: true)]
    }

    public mutating func next() -> FolderWalkEntry? {
        while found.isEmpty {
            guard let (folder, top) = folders.popLast() else { return nil }
            autoreleasepool { list(folder, top: top) }
        }
        return found.removeLast()
    }

    private mutating func list(_ folder: String, top: String?) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return }
        for name in names {
            let path = folder + "/" + name
            guard let info = Self.look(path) else { continue }
            let entryTop = top ?? name
            let isTop = top == nil
            if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) {
                // Another volume mounted here: not this folder's.
                guard Self.device(info) == device else { continue }
                found.append(Self.entry(info, top: entryTop, isTop: isTop, isFolder: true))
                folders.append((path, entryTop))
            } else {
                if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink > 1 {
                    guard linked.insert(FileID(device: Self.device(info), inode: UInt64(info.st_ino))).inserted else { continue }
                }
                found.append(Self.entry(info, top: entryTop, isTop: isTop, isFolder: false))
            }
        }
    }

    private static func device(_ info: stat) -> UInt64 { UInt64(bitPattern: Int64(info.st_dev)) }

    private static func look(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    private static func entry(_ info: stat, top: String?, isTop: Bool, isFolder: Bool) -> FolderWalkEntry {
        let time = info.modified
        return FolderWalkEntry(top: top, isTop: isTop, isFolder: isFolder, bytes: Int64(info.st_blocks) * 512,
                               modified: Int64(time.tv_sec) * 1000 + Int64(time.tv_nsec) / 1_000_000)
    }
}

/// A count's stop, shared with the thread that counts.
public final class FolderCountStop: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    public init() {}

    public func stop() { lock.withLock { stopped = true } }
    public var isStopped: Bool { lock.withLock { stopped } }
}
