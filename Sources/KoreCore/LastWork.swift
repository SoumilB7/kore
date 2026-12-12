import Foundation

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

public struct LastWorkBook: Codable, Sendable, Equatable {
    public var v = 1
    public var dirs: [String: LastWorkEntry] = [:]

    public static let cap = 20_000

    public init(dirs: [String: LastWorkEntry] = [:]) { self.dirs = dirs }

    public mutating func note(_ file: String, _ entry: LastWorkEntry, home: String) {
        for folder in Self.folders(of: file, home: home) { dirs[folder] = entry }
    }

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

    public func entry(_ folder: String) -> LastWorkEntry? { dirs[Self.clean(folder)] }

    public mutating func forget(chat: String, cli: String) {
        dirs = dirs.filter { $0.value.chat != chat || $0.value.cli != cli }
    }

    public mutating func trim(to cap: Int = Self.cap) {
        guard dirs.count > cap else { return }
        let gone = dirs.sorted { $0.value.at != $1.value.at ? $0.value.at < $1.value.at : $0.key < $1.key }.prefix(dirs.count - cap)
        for (folder, _) in gone { dirs[folder] = nil }
    }

    static func clean(_ path: String) -> String {
        let standard = (path as NSString).standardizingPath
        return standard.count > 1 && standard.hasSuffix("/") ? String(standard.dropLast()) : standard
    }
}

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

    public func loadLater() { queue.async { self.load() } }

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

    public func entry(_ folder: String) -> LastWorkEntry? { lock.withLock { book.entry(folder) } }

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

    public func flush() {
        load()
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

    static func write(_ data: Data, to url: URL) {
        let folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8))")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(temporary.path, url.path) != 0 { try? FileManager.default.removeItem(at: temporary) }
    }

    public var snapshot: LastWorkBook { lock.withLock { book } }
}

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
