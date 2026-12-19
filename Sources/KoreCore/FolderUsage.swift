import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public struct FolderUsage: Codable, Sendable, Equatable {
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

    public var bytes: Int64 = 0
    public var files = 0
    public var folders = 0
    public var biggest: [Item] = []
    public var modified: Int64?
    public var done = false
    public var limited = false
    public var unread: Int?

    public var partial: Bool { limited || (unread ?? 0) > 0 }
    public var unreadable: Bool { done && files + folders == 0 && (unread ?? 0) > 0 }

    public init(
        bytes: Int64 = 0, files: Int = 0, folders: Int = 0, biggest: [Item] = [], modified: Int64? = nil, done: Bool = false, limited: Bool = false,
        unread: Int? = nil
    ) {
        self.bytes = bytes
        self.files = files
        self.folders = folders
        self.biggest = biggest
        self.modified = modified
        self.done = done
        self.limited = limited
        self.unread = unread
    }
}

public struct FolderWalkEntry: Sendable, Equatable {
    public var top: String?
    public var isTop: Bool
    public var isFolder: Bool
    public var bytes: Int64
    public var modified: Int64?

    public init(top: String?, isTop: Bool = false, isFolder: Bool, bytes: Int64, modified: Int64? = nil) {
        self.top = top
        self.isTop = isTop
        self.isFolder = isFolder
        self.bytes = bytes
        self.modified = modified
    }
}

protocol FolderWalkSource {
    mutating func next() -> FolderWalkEntry?
    var unread: Int { get }
}

extension FolderWalkSource {
    var unread: Int { 0 }
}

public struct FolderCount: Sendable {
    static let biggestShown = 3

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

    public func snapshot(done: Bool = false, limited: Bool = false, unread: Int = 0) -> FolderUsage {
        var shown = usage
        shown.biggest = tops.map { FolderUsage.Item(name: $0.key, bytes: $0.value.bytes, folder: $0.value.folder) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
            .prefix(Self.biggestShown).map { $0 }
        shown.done = done
        shown.limited = limited
        shown.unread = unread > 0 ? unread : nil
        return shown
    }
}

public enum FolderCounting {
    public static let limit = 400_000
    public static let every = 2_000

    static func run<Source: FolderWalkSource>(
        _ source: inout Source, limit: Int = limit, every: Int = every,
        cancelled: () -> Bool, progress: (FolderUsage) -> Void
    ) -> FolderUsage? {
        var count = FolderCount()
        var seen = 0
        while let entry = source.next() {
            if cancelled() { return nil }
            if seen >= limit { return count.snapshot(done: true, limited: true, unread: source.unread) }
            count.add(entry)
            seen += 1
            if seen % max(1, every) == 0 { progress(count.snapshot(unread: source.unread)) }
        }
        if cancelled() { return nil }
        return count.snapshot(done: true, unread: source.unread)
    }

    public static func disk(_ path: String, limit: Int = limit, every: Int = every, cancelled: () -> Bool, progress: (FolderUsage) -> Void) -> FolderUsage? {
        guard var walk = DiskWalk(path) else { return nil }
        return run(&walk, limit: limit, every: every, cancelled: cancelled, progress: progress)
    }
}

struct DiskWalk: FolderWalkSource {
    private struct FileID: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    private let device: UInt64
    private var folders: [(path: String, top: String?)]
    private var found: [FolderWalkEntry] = []
    private var linked: Set<FileID> = []
    private(set) var unread = 0

    init?(_ path: String) {
        guard let info = Self.look(path), info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return nil }
        device = Self.device(info)
        folders = [(path, nil)]
        found = [Self.entry(info, top: nil, isTop: false, isFolder: true)]
    }

    mutating func next() -> FolderWalkEntry? {
        while found.isEmpty {
            guard let (folder, top) = folders.popLast() else { return nil }
            autoreleasepool { list(folder, top: top) }
        }
        return found.removeLast()
    }

    private mutating func list(_ folder: String, top: String?) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else {
            unread += 1
            return
        }
        for name in names {
            let path = folder + "/" + name
            guard let info = Self.look(path) else { continue }
            let entryTop = top ?? name
            let isTop = top == nil
            if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) {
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

public final class FolderCountStop: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    public init() {}

    public func stop() { lock.withLock { stopped = true } }
    public var isStopped: Bool { lock.withLock { stopped } }
}
