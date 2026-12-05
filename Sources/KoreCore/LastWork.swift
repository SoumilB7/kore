import Foundation

// A folder's "last work" (the owner, 2026-12-04): the chat that last edited a file in it or
// under it, and when. Only an agent's file edits count (Claude's Edit, Write, MultiEdit and
// NotebookEdit, Codex's file changes), never commands. Each device keeps its own book: the
// Mac in `last-work.json` in Kore's support folder, a box through kore-host in its state
// folder. The chat's title isn't kept: it's read as the row shows, so a rename never goes stale.

/// One folder's last work: which chat (the CLI's session id, a box's chat id), on which CLI, the
/// folder the chat runs in (where it reopens), and when (unix seconds).
public struct LastWorkEntry: Codable, Sendable, Equatable {
    public var chat: String
    public var cli: String
    public var folder: String
    public var at: Int64

    public init(chat: String, cli: String, folder: String, at: Int64) {
        self.chat = chat
        self.cli = cli
        self.folder = folder
        self.at = at
    }
}

/// Every folder's last work, as kept on disk: `{"v":1,"dirs":{"<abs dir>":{…}}}`.
public struct LastWorkBook: Codable, Sendable, Equatable {
    public var v = 1
    public var dirs: [String: LastWorkEntry] = [:]

    /// Folders kept at most; past it the least recent go.
    public static let cap = 20_000

    public init(dirs: [String: LastWorkEntry] = [:]) { self.dirs = dirs }

    /// An edit to `file`: its folder and every folder above it, up to `home` (outside home, up
    /// to the top, never `/` itself).
    public mutating func note(_ file: String, _ entry: LastWorkEntry, home: String) {
        for folder in Self.folders(of: file, home: home) { dirs[folder] = entry }
    }

    /// The folders an edit to `file` marks, nearest first.
    public static func folders(of file: String, home: String) -> [String] {
        let home = clean(home)
        var folder = (clean(file) as NSString).deletingLastPathComponent
        var out: [String] = []
        while folder.count > 1, folder.hasPrefix("/") {
            out.append(folder)
            if folder == home { break }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return out
    }

    /// A folder's last work: one lookup.
    public func entry(_ folder: String) -> LastWorkEntry? { dirs[Self.clean(folder)] }

    /// A chat deleted for good: its folders forget it.
    public mutating func forget(chat: String, cli: String) {
        dirs = dirs.filter { $0.value.chat != chat || $0.value.cli != cli }
    }

    /// At most `cap` folders: the least recent go (a tie, by path, so it's the same every time).
    public mutating func trim(to cap: Int = Self.cap) {
        guard dirs.count > cap else { return }
        let gone = dirs.sorted { $0.value.at != $1.value.at ? $0.value.at < $1.value.at : $0.key < $1.key }.prefix(dirs.count - cap)
        for (folder, _) in gone { dirs[folder] = nil }
    }

    /// A path as it's kept: standardized, no trailing slash.
    static func clean(_ path: String) -> String {
        let standard = (path as NSString).standardizingPath
        return standard.count > 1 && standard.hasSuffix("/") ? String(standard.dropLast()) : standard
    }
}

/// A device's book on disk: edits noted as they come (a few dictionary writes on the caller's
/// thread), written off it at most once every `delay`, whole and atomic, owner-only (0600);
/// read once, off the main thread, at start (`load`). Thread-safe.
public final class LastWorkFile: @unchecked Sendable {
    public let url: URL
    private let home: String
    private let delay: TimeInterval
    private let clock: @Sendable () -> Date
    private let queue = DispatchQueue(label: "kore.last-work", qos: .utility)
    private let lock = NSLock()
    private var book = LastWorkBook()
    private var loaded = false
    private var dirty = false
    private var due = false

    public init(url: URL, home: String, delay: TimeInterval = 3, clock: @escaping @Sendable () -> Date = Date.init) {
        self.url = url
        self.home = home
        self.delay = delay
        self.clock = clock
    }

    /// Reads the file (once): what was noted before it's read stays, newer than what it held.
    public func load() {
        let read = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(LastWorkBook.self, from: $0) }
        lock.withLock {
            guard !loaded else { return }
            loaded = true
            guard let read else { return }
            var merged = read
            for (folder, entry) in book.dirs { merged.dirs[folder] = entry }
            book = merged
        }
    }

    /// Reads it on the background queue.
    public func loadLater() { queue.async { self.load() } }

    /// A chat's edits: each file's folder and those above it, now.
    public func note(_ files: [String], chat: String, cli: String, folder: String) {
        guard !files.isEmpty else { return }
        let entry = LastWorkEntry(chat: chat, cli: cli, folder: folder, at: Int64(clock().timeIntervalSince1970))
        let schedule = lock.withLock { () -> Bool in
            for file in files { book.note(file, entry, home: home) }
            dirty = true
            defer { due = true }
            return !due
        }
        if schedule { queue.asyncAfter(deadline: .now() + delay) { self.flush() } }
    }

    /// A folder's last work.
    public func entry(_ folder: String) -> LastWorkEntry? { lock.withLock { book.entry(folder) } }

    /// A chat deleted for good: gone from every folder, and from the file soon.
    public func forget(chat: String, cli: String) {
        let schedule = lock.withLock { () -> Bool in
            let before = book.dirs.count
            book.forget(chat: chat, cli: cli)
            guard book.dirs.count != before else { return false }
            dirty = true
            defer { due = true }
            return !due
        }
        if schedule { queue.asyncAfter(deadline: .now() + delay) { self.flush() } }
    }

    /// Writes what's changed now (the timer's write; tests call it straight).
    public func flush() {
        load()  // never over what the file held: it's read first (once)
        let data = lock.withLock { () -> Data? in
            due = false
            guard dirty else { return nil }
            dirty = false
            book.trim()
            return try? JSONEncoder().encode(book)
        }
        guard let data else { return }
        Self.write(data, to: url)
    }

    /// Whole or not at all: a private temporary file beside it, then a rename over it.
    static func write(_ data: Data, to url: URL) {
        let folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8))")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(temporary.path, url.path) != 0 { try? FileManager.default.removeItem(at: temporary) }
    }

    /// Tests: the book as it stands.
    public var snapshot: LastWorkBook { lock.withLock { book } }
}

/// A folder's last work as a device answers it: the chat's title as it is now.
public struct LastWorkSeen: Codable, Sendable, Equatable {
    public var chat: String
    public var cli: String
    public var title: String
    public var at: Int64

    public init(chat: String, cli: String, title: String, at: Int64) {
        self.chat = chat
        self.cli = cli
        self.title = title
        self.at = at
    }

    /// "2h ago": how long since, in the row's few words.
    public static func ago(_ at: Int64, now: Date) -> String {
        let seconds = max(0, Int64(now.timeIntervalSince1970) - at)
        let minutes = seconds / 60, hours = minutes / 60, days = hours / 24
        return switch seconds {
        case ..<60: "just now"
        case ..<3600: "\(minutes)m ago"
        case ..<86400: "\(hours)h ago"
        case ..<(86400 * 30): "\(days)d ago"
        case ..<(86400 * 365): "\(days / 30)mo ago"
        default: "\(days / 365)y ago"
        }
    }
}
