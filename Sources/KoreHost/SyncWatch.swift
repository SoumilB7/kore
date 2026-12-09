import Foundation
import KoreCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// `sync.watch`: one client's watch on one served folder, for the Mac's two-way sync. First the
/// folder's whole list goes (`sync.changed` with `all`, in pieces), then what changes, gathered
/// (`SyncGather`: `settle` when quiet, wider while changes keep coming) and sent as one
/// `sync.changed {folder, paths}`. Linux watches with inotify (a watch per
/// carried folder, added as folders appear), macOS with FSEvents (for tests). Nothing polls; it all
/// ends with `sync.unwatch` or the client's link. Reading the tree, its ignore rules and the
/// messages' JSON all happen off the main thread, one batch at a time: a flood of files (a clone
/// into the folder) never holds up the box's chats.
@MainActor
final class SyncWatch {
    let folder: String
    /// 0.3.14: this watch's id, with its whole list: a client's next link names it to take the
    /// watch up again where it was, rather than have the whole list again.
    let id = String(UUID().uuidString.lowercased().prefix(12))
    /// Its client takes it up again after a drop: it's kept through one, and what it sent last
    /// is kept for the client's next link (which may come before this one is seen to end).
    var keeps = false
    /// Messages sent so far; the last of them, up to `keptBytes`, when it `keeps`.
    private(set) var sent = 0
    private var recent: [Data] = []
    private var recentBytes = 0
    static let keptBytes = 512 * 1024
    static let keptFor: TimeInterval = 600
    /// 0.3.14: its client compares hash trees (`SyncTreeWire`): set before `start`, the folder's
    /// content hashes (the box's, kept across watches). The whole list goes as the root's hash
    /// alone, the client asks for the folders that differ (`treeListing`), changes carry content
    /// hashes, and a file touched but not changed isn't said.
    var hashes: SyncHashCache?
    /// The folder's hash tree, once read.
    private(set) var folders: SyncFolders?
    private let tree: SyncTree
    /// Where its messages go: the link's socket (nowhere while it's parked: `since` has them).
    var push: (Data) -> Void
    private var pending: Set<String> = []
    /// The whole list is due again (inotify dropped events).
    private var everything = false
    private var flush: DispatchWorkItem?
    /// How long changes gather: `settle` when quiet, 2 s then 5 s while they keep coming.
    private(set) var gather: SyncGather
    /// The clock the gather reads (tests: their own).
    var now: () -> TimeInterval = SyncClock.now
    /// A batch is being read off the main thread: the next waits for it.
    private var working = false
    #if canImport(Darwin)
    private var watcher: FolderWatcher?
    #else
    private var inotify: Inotify?
    #endif

    /// How many files one `sync.changed` carries at most.
    nonisolated static let piece = 2000

    init(folder: String, settle: TimeInterval = 0.3, push: @escaping (Data) -> Void) {
        self.folder = folder
        gather = SyncGather(steps: [settle] + SyncGather.steps.dropFirst())
        self.push = push
        tree = SyncTree(root: URL(fileURLWithPath: folder))
    }

    /// How many files the whole list carries at most: past it the list isn't sent (`capped`).
    nonisolated static let fileCap = 200_000
    private var stopped = false

    /// Starts watching, then sends the whole list. The walks run off the main thread, so a big
    /// folder never holds up the box's chats.
    func start() {
        #if canImport(Darwin)
        let real = realPath(folder)
        let base = real.hasSuffix("/") ? real : real + "/"
        watcher = FolderWatcher(URL(fileURLWithPath: folder), latency: 0.05) { [weak self] paths in
            for path in paths {
                if path == real { self?.noted("") } else if path.hasPrefix(base) { self?.noted(String(path.dropFirst(base.count))) }
            }
        }
        #endif
        let tree = tree
        Task.detached(priority: .utility) { [weak self] in
            // A missing folder is said as such: never an empty list, which would read as every
            // file deleted.
            guard tree.rootExists else {
                await self?.done([], missing: true)
                return
            }
            #if canImport(Darwin)
            let files = tree.list(cap: Self.fileCap)
            await self?.begin(files)
            #else
            // One walk: the files and the folders. A watch per folder, under the user's inotify
            // limit: past half of it, none, and the client asks for the list again when it wants it.
            let limit = Inotify.limit()
            let half = limit.map { $0 / 2 } ?? Inotify.defaultCap
            let scan = tree.scan(fileCap: Self.fileCap, folderCap: half + 1)
            let inotify = scan.folderCount > half ? nil : Inotify(tree: tree, folders: scan.folders, cap: half)
            await self?.begin(scan.files, inotify: inotify, unwatched: inotify == nil ? (limit, scan.folderCount) : nil)
            #endif
        }
    }

    private func missing() {
        listed = true
        guard !stopped else { return }
        emit(message([], all: true, more: false, extra: ["missing": true]))
    }

    #if canImport(Darwin)
    private func begin(_ files: [String: SyncStat]?) {
        guard !stopped else { return }
        sendAll(files)
    }
    #else
    private func begin(_ files: [String: SyncStat]?, inotify: Inotify?, unwatched: (limit: Int?, folders: Int)?) {
        guard !stopped else { return inotify?.stop() ?? () }
        if let unwatched { watching = (false, unwatched.limit, unwatched.folders) }
        self.inotify = inotify
        inotify?.resume { [weak self] paths in
            for relative in paths { self?.noted(relative) }
        }
        sendAll(files)
    }
    #endif

    /// Whether the folder is watched, and if not, inotify's limit and the folders counted.
    private(set) var watching: (on: Bool, limit: Int?, folders: Int?) = (true, nil, nil)

    /// It said its whole list and watches still: what it sends from here is all that changes,
    /// so a client that had the list can go on from it.
    var resumable: Bool { listed && watching.on && !stopped && !everything }

    private func emit(_ data: Data) {
        sent += 1
        if keeps {
            recent.append(data)
            recentBytes += data.count
            while recentBytes > Self.keptBytes, !recent.isEmpty { recentBytes -= recent.removeFirst().count }
        }
        push(data)
    }

    /// The first message still kept (1-based): before it, they're gone.
    var firstKept: Int { sent - recent.count + 1 }

    /// What it sent after the client's `seen`th message, or nil when some of that isn't kept.
    func since(_ seen: Int) -> [Data]? {
        guard keeps, seen <= sent, seen + 1 >= firstKept else { return nil }
        return Array(recent.suffix(sent - seen))
    }

    func stop() {
        stopped = true
        flush?.cancel()
        flush = nil
        pending = []
        #if canImport(Darwin)
        watcher?.stop()
        watcher = nil
        #else
        inotify?.stop()
        inotify = nil
        #endif
    }

    /// A path changed (its folder's watch said so); "" for the folder itself.
    func noted(_ relative: String) {
        if relative.isEmpty { everything = true } else { pending.insert(relative) }
        tree.forget(relative)
        guard flush == nil, !working, listed else { return }
        schedule(gather.delay(at: now()))
    }

    private func schedule(_ delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.send() } }
        flush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// What changed since the last batch, read and encoded off the main thread; one batch at a
    /// time, and what comes meanwhile goes in the next.
    private func send() {
        flush = nil
        // Until the first list has gone, what changed goes after it (and in tree mode only if
        // its bytes differ from the list's).
        guard !working, !stopped, listed else { return }
        gather.sent(at: now())
        let tree = tree, folder = folder, watching = watching
        if everything {
            everything = false
            pending = []
            working = true
            let hashes = hashes, id = id
            Task.detached(priority: .utility) { [weak self] in
                guard tree.rootExists else {
                    await self?.done([], missing: true)
                    return
                }
                let files = tree.list(cap: Self.fileCap)
                if let hashes, let built = Self.hashTree(files, tree: tree, hashes: hashes) {
                    await self?.done([Self.rootMessage(built, folder: folder, watching: watching, id: id)], folders: built)
                    return
                }
                await self?.done(Self.all(files, folder: folder, watching: watching))
            }
            return
        }
        guard !pending.isEmpty else { return }
        let paths = pending
        pending = []
        working = true
        if let hashes, folders != nil {
            Task.detached(priority: .utility) { [weak self] in
                let changed = Self.changed(paths, tree: tree, hashes: hashes)
                await self?.told(changed)
            }
            return
        }
        Task.detached(priority: .utility) { [weak self] in
            let messages = Self.changes(paths, tree: tree, folder: folder)
            await self?.done(messages)
        }
    }

    /// Tree mode: the changed paths' files now, hashed, and the ones gone (nil).
    nonisolated static func changed(_ paths: Set<String>, tree: SyncTree, hashes: SyncHashCache) -> [(String, SyncStat?)] {
        var out: [(String, SyncStat?)] = []
        var seen: Set<String> = []
        for relative in paths.sorted() where !tree.ignored(relative) {
            let now = tree.list(at: relative)
            if now.isEmpty, !(FileManager.default.fileExists(atPath: tree.url(relative).path) && tree.exact(relative)) {
                if seen.insert(relative).inserted { out.append((relative, nil)) }
            }
            for path in now.keys.sorted() where seen.insert(path).inserted { out.append((path, hashes.stat(tree, path) ?? now[path])) }
        }
        return out
    }

    /// Tree mode: the changes go into the tree; a file whose bytes didn't change (touched, saved
    /// as it was, checked out again) isn't said at all.
    private func told(_ changed: [(String, SyncStat?)]) {
        var entries: [[String: Any]] = []
        for (path, stat) in changed {
            guard let folders else { break }
            if let stat {
                let had = folders.file(path)
                folders.set(path, stat)
                if let had, let hash = had.hash, hash == stat.hash, had.size == stat.size { continue }
                entries.append(Self.entry(path, stat))
            } else {
                folders.remove(path)
                entries.append(["p": path, "gone": true])
            }
        }
        done(stride(from: 0, to: entries.count, by: Self.piece).map {
            Self.message(Array(entries[$0..<min($0 + Self.piece, entries.count)]), folder: folder, all: false, more: false)
        })
    }

    /// 1.10 `sync.flush`: what this watch still has to say (changes gathered, a batch being read,
    /// the first whole list); 0 once it has said everything it knows.
    var unsettled: Int { pending.count + (working || everything || !listed ? 1 : 0) }
    private var listed = false

    /// Gathered changes go now rather than after `settle`.
    func flushNow() {
        guard let flush, !working else { return }
        flush.cancel()
        self.flush = nil
        send()
    }

    /// A batch read: its messages go, and the next starts if more came meanwhile.
    private func done(_ messages: [Data], missing: Bool = false, folders: SyncFolders? = nil) {
        if let folders { self.folders = folders }
        working = false
        listed = true
        guard !stopped else { return }
        if missing { self.missing() }
        messages.forEach(emit)
        guard everything || !pending.isEmpty, flush == nil else { return }
        // Changes came while the batch was read: they keep coming.
        schedule(gather.delay(at: now()))
    }

    /// The whole list as it first goes, built off the main thread.
    private func sendAll(_ files: [String: SyncStat]?) {
        let folder = folder, watching = watching, id = id, tree = tree
        working = true
        if let hashes {
            Task.detached(priority: .utility) { [weak self] in
                let built = Self.hashTree(files, tree: tree, hashes: hashes)
                let messages = built.map { [Self.rootMessage($0, folder: folder, watching: watching, id: id)] } ?? Self.all(nil, folder: folder, watching: watching)
                await self?.done(messages, folders: built)
            }
            return
        }
        Task.detached(priority: .utility) { [weak self] in
            let messages = Self.all(files, folder: folder, watching: watching, id: id)
            await self?.done(messages)
        }
    }

    /// The listed files' hash tree, each file's content hash read (or known already).
    nonisolated static func hashTree(_ files: [String: SyncStat]?, tree: SyncTree, hashes: SyncHashCache) -> SyncFolders? {
        guard let files else { return nil }
        let folders = SyncFolders()
        for path in files.keys { if let stat = hashes.stat(tree, path) { folders.set(path, stat) } }
        return folders
    }

    /// The whole list as a hash tree: its root's hash, and how many files it holds.
    nonisolated static func rootMessage(_ folders: SyncFolders, folder: String, watching: (on: Bool, limit: Int?, folders: Int?), id: String) -> Data {
        message([], folder: folder, all: true, more: false, watching: watching, extra: ["watch": id, "tree": folders.root, "files": folders.count])
    }

    /// 0.3.14 `sync.tree`: the asked folders' own files and subfolders' hashes, as many folders as
    /// fit in `piece` entries (one at least, up to `treeMax`); a folder the box doesn't have is
    /// said gone. Nil before the tree is read, or for a folder too big to say in one.
    func treeListing(_ asked: [String]) -> [String: Any]? {
        guard let folders else { return nil }
        var out: [String: Any] = [:]
        var entries = 0
        for path in asked {
            guard let listing = folders.listing(path) else {
                out[path] = ["gone": true]
                continue
            }
            let size = listing.files.count + listing.folders.count
            if entries > 0, entries + size > Self.piece { break }
            guard size <= Self.treeMax else { return nil }
            entries += size
            out[path] = [
                "f": listing.files.map { name, stat -> [Any] in [name, stat.size, stat.mtime] + (stat.hash.map { [$0] } ?? []) },
                "d": listing.folders.map { [$0.key, $0.value] },
            ]
        }
        return out
    }

    /// Entries one folder may have to be told in one reply (else the whole list goes instead).
    nonisolated static let treeMax = 50_000

    /// The changed paths' files now (a folder's whole tree), and the ones gone, in pieces.
    nonisolated static func changes(_ paths: Set<String>, tree: SyncTree, folder: String) -> [Data] {
        var entries: [[String: Any]] = []
        var seen: Set<String> = []
        for relative in paths.sorted() where !tree.ignored(relative) {
            let now = tree.list(at: relative)
            if now.isEmpty, !(FileManager.default.fileExists(atPath: tree.url(relative).path) && tree.exact(relative)) {
                if seen.insert(relative).inserted { entries.append(["p": relative, "gone": true]) }
            }
            for (path, stat) in now where seen.insert(path).inserted { entries.append(entry(path, stat)) }
        }
        return stride(from: 0, to: entries.count, by: piece).map {
            message(Array(entries[$0..<min($0 + piece, entries.count)]), folder: folder, all: false, more: false)
        }
    }

    /// The whole list, in pieces; past the cap, one empty piece saying so.
    nonisolated static func all(_ files: [String: SyncStat]?, folder: String, watching: (on: Bool, limit: Int?, folders: Int?), id: String? = nil) -> [Data] {
        guard let files else { return [message([], folder: folder, all: true, more: false, watching: watching, extra: ["capped": fileCap])] }
        let extra: [String: Any] = id.map { ["watch": $0] } ?? [:]
        let entries = files.keys.sorted().map { entry($0, files[$0]!) }
        var messages: [Data] = []
        var start = 0
        repeat {
            let end = min(start + piece, entries.count)
            messages.append(message(Array(entries[start..<end]), folder: folder, all: true, more: end < entries.count, watching: watching, extra: extra))
            start = end
        } while start < entries.count
        return messages
    }

    private nonisolated static func entry(_ path: String, _ stat: SyncStat) -> [String: Any] {
        var entry: [String: Any] = ["p": path, "s": stat.size, "m": stat.mtime]
        if let hash = stat.hash { entry["h"] = hash }
        return entry
    }

    private func message(_ paths: [[String: Any]], all: Bool, more: Bool, extra: [String: Any] = [:]) -> Data {
        Self.message(paths, folder: folder, all: all, more: more, watching: watching, extra: extra)
    }

    private nonisolated static func message(
        _ paths: [[String: Any]], folder: String, all: Bool, more: Bool, watching: (on: Bool, limit: Int?, folders: Int?) = (true, nil, nil),
        extra: [String: Any] = [:]
    ) -> Data {
        var object: [String: Any] = ["t": "sync.changed", "folder": folder, "paths": paths]
        object.merge(extra) { _, new in new }
        if all {
            object["all"] = true
            if !watching.on {
                object["watching"] = false
                object["limit"] = watching.limit
                object["folders"] = watching.folders
            }
        }
        if more { object["more"] = true }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
}

#if !canImport(Darwin)
/// inotify over a carried tree: a watch on each real folder sync carries (never through a link),
/// one more as each appears, up to `cap`. Made off the main thread, and read on a queue of its own
/// (a new folder's tree is walked there): the main thread gets each read's paths as one batch.
private final class Inotify: @unchecked Sendable {
    private let fd: Int32
    private let tree: SyncTree
    private let cap: Int
    /// `folders` and `changed` are touched on `queue` only, once reading starts.
    private let queue = DispatchQueue(label: "kore-host.sync.inotify")
    private var changed: (@MainActor ([String]) -> Void)?
    private var folders: [Int32: String] = [:]
    private var source: DispatchSourceRead?

    /// Watches made when the limit can't be read.
    static let defaultCap = 4096

    // <sys/inotify.h>
    private static let attrib: UInt32 = 0x4, closeWrite: UInt32 = 0x8, movedFrom: UInt32 = 0x40, movedTo: UInt32 = 0x80
    private static let create: UInt32 = 0x100, delete: UInt32 = 0x200, deleteSelf: UInt32 = 0x400, moveSelf: UInt32 = 0x800
    private static let overflow: UInt32 = 0x4000, ignored: UInt32 = 0x8000, isDir: UInt32 = 0x4000_0000
    private static let onlyDir: UInt32 = 0x0100_0000, dontFollow: UInt32 = 0x0200_0000
    private static let mask = attrib | closeWrite | movedFrom | movedTo | create | delete | deleteSelf | moveSelf | onlyDir | dontFollow

    /// `folders`: the scan's real folders, watched as they are (no second walk).
    init?(tree: SyncTree, folders list: [String], cap: Int) {
        let fd = inotify_init1(Int32(O_NONBLOCK | O_CLOEXEC))
        guard fd >= 0 else { return nil }
        self.fd = fd
        self.tree = tree
        self.cap = cap
        for folder in list.prefix(cap) {
            let wd = inotify_add_watch(fd, tree.url(folder).path, Self.mask)
            if wd >= 0 { folders[wd] = folder }
        }
    }

    /// Starts reading its events (on its queue); each read's paths go to `changed` together.
    @MainActor func resume(_ changed: @escaping @MainActor ([String]) -> Void) {
        let fd = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        source.setCancelHandler { _ = close(fd) }
        queue.sync { self.changed = changed }
        source.resume()
        self.source = source
    }

    @MainActor func stop() {
        if let source {
            source.cancel()
        } else {
            _ = close(fd)
        }
        source = nil
        queue.async { [self] in
            changed = nil
            folders = [:]
        }
    }

    /// `fs.inotify.max_user_watches`.
    static func limit() -> Int? {
        (try? String(contentsOfFile: "/proc/sys/fs/inotify/max_user_watches", encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Watches a real folder and the carried real folders under it, up to the cap.
    private func add(_ relative: String) {
        var queue = [relative]
        while let folder = queue.popLast(), folders.count < cap {
            guard folder.isEmpty || (tree.plain(folder) && !tree.ignored(folder)) else { continue }
            let wd = inotify_add_watch(fd, tree.url(folder).path, Self.mask)
            guard wd >= 0 else { continue }
            folders[wd] = folder
            queue += tree.subfolders(folder)
        }
    }

    /// On `queue`: everything inotify holds now, handed to the main thread as one batch.
    private func read() {
        guard let changed else { return }
        var batch: [String] = []
        defer {
            if !batch.isEmpty {
                let paths = batch
                DispatchQueue.main.async { MainActor.assumeIsolated { changed(paths) } }
            }
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in Glibc_read(fd, raw.baseAddress, raw.count) }
            guard count > 0 else { return }
            var offset = 0
            while offset + 16 <= count {
                let (wd, mask, length) = buffer.withUnsafeBytes { raw in
                    (raw.loadUnaligned(fromByteOffset: offset, as: Int32.self), raw.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self),
                     Int(raw.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self)))
                }
                let nameBytes = buffer[(offset + 16)..<min(offset + 16 + length, count)].prefix { $0 != 0 }
                let name = String(decoding: nameBytes, as: UTF8.self)
                offset += 16 + length
                if mask & Self.overflow != 0 {
                    batch.append("")
                    continue
                }
                if mask & Self.ignored != 0 {
                    folders[wd] = nil
                    continue
                }
                guard let folder = folders[wd] else { continue }
                if name.isEmpty {
                    // The folder itself went or moved.
                    if mask & (Self.deleteSelf | Self.moveSelf) != 0, !folder.isEmpty { batch.append(folder) }
                    continue
                }
                let relative = folder.isEmpty ? name : folder + "/" + name
                if mask & Self.isDir != 0, mask & (Self.create | Self.movedTo) != 0 { add(relative) }
                batch.append(relative)
            }
        }
    }
}

private func Glibc_read(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    read(fd, buffer, count)
}
#endif

extension HostDaemon {
    /// 0.3.14 (the owner: flaky wifi, few bytes): a gone link's watch, kept going for its
    /// client's next link to take up (`SyncWatch.keptFor` at most). What it sends meanwhile is
    /// kept by the watch; once more came than it keeps, the client can't take it up, and it ends.
    func park(_ watch: SyncWatch, client: String) {
        let key = client + "\n" + watch.folder
        parkedSyncs.removeValue(forKey: key)?.stop()
        parkedSyncs[key] = watch
        let had = watch.sent
        watch.push = { [weak self, weak watch] _ in
            guard let self, let watch, watch.firstKept > had + 1, self.parkedSyncs[key] === watch else { return }
            self.parkedSyncs[key] = nil
            watch.stop()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + SyncWatch.keptFor) { [weak self, weak watch] in
            MainActor.assumeIsolated {
                guard let self, let watch, self.parkedSyncs[key] === watch else { return }
                self.parkedSyncs[key] = nil
                watch.stop()
            }
        }
    }

    /// The client's kept watch of `folder`, taken out when `id` names it; any other ends.
    func unpark(client: String, folder: String, id: String?) -> SyncWatch? {
        guard let watch = parkedSyncs.removeValue(forKey: client + "\n" + folder) else { return nil }
        guard let id, watch.id == id else {
            watch.stop()
            return nil
        }
        return watch
    }
}
