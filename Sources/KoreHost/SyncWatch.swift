import Foundation
import KoreCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@MainActor
final class SyncWatch {
    let folder: String
    let id = String(UUID().uuidString.lowercased().prefix(12))
    var keeps = false
    private(set) var sent = 0
    private var recent: [Data] = []
    private var recentBytes = 0
    static let keptBytes = 512 * 1024
    static let keptFor: TimeInterval = 600
    var hashes: SyncHashCache?
    private(set) var folders: SyncFolders?
    private let tree: SyncTree
    var push: (Data) -> Void
    private var pending: Set<String> = []
    private var everything = false
    private var flush: DispatchWorkItem?
    private(set) var gather: SyncGather
    var now: () -> TimeInterval = SyncClock.now
    private var working = false
    #if canImport(Darwin)
    private var watcher: FolderWatcher?
    #else
    private var inotify: Inotify?
    #endif

    nonisolated static let piece = 2000

    private let gitEnv: [String: String]

    init(folder: String, settle: TimeInterval = 0.3, gitEnv: [String: String] = [:], push: @escaping (Data) -> Void) {
        self.folder = folder
        self.gitEnv = gitEnv
        gather = SyncGather(steps: [settle] + SyncGather.steps.dropFirst())
        self.push = push
        tree = SyncTree(root: URL(fileURLWithPath: folder))
    }

    nonisolated static let fileCap = 200_000
    private var stopped = false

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
        let tree = tree, env = gitEnv
        Task.detached(priority: .utility) { [weak self] in
            guard tree.rootExists else {
                await self?.done([], missing: true)
                return
            }
            let git = await Self.learn(tree, env)
            #if canImport(Darwin)
            let files = tree.list(cap: Self.fileCap)
            await self?.begin(files, git: git, biggest: files == nil ? tree.heaviest(cap: Self.fileCap) : nil)
            #else
            let limit = Inotify.limit()
            let half = limit.map { $0 / 2 } ?? Inotify.defaultCap
            let scan = tree.scan(fileCap: Self.fileCap, folderCap: half + 1)
            let inotify = scan.folderCount > half ? nil : Inotify(tree: tree, folders: scan.folders, cap: half)
            await self?.begin(
                scan.files, git: git, biggest: scan.files == nil ? tree.heaviest(cap: Self.fileCap) : nil, inotify: inotify,
                unwatched: inotify == nil ? (limit, scan.folderCount) : nil)
            #endif
        }
    }

    private func missing() {
        listed = true
        guard !stopped else { return }
        emit(message([], all: true, more: false, extra: ["missing": true]))
    }

    nonisolated static func learn(_ tree: SyncTree, _ env: [String: String]) async -> SyncGitFacts {
        let git = await SyncGitFacts.read(tree, env: env)
        tree.use(git)
        return git
    }

    #if canImport(Darwin)
    private func begin(_ files: [String: SyncStat]?, git: SyncGitFacts, biggest: String?) {
        guard !stopped else { return }
        sendAll(files, git: git, biggest: biggest)
    }
    #else
    private func begin(_ files: [String: SyncStat]?, git: SyncGitFacts, biggest: String?, inotify: Inotify?, unwatched: (limit: Int?, folders: Int)?) {
        guard !stopped else { return inotify?.stop() ?? () }
        if let unwatched { watching = (false, unwatched.limit, unwatched.folders) }
        self.inotify = inotify
        inotify?.resume { [weak self] paths in
            for relative in paths { self?.noted(relative) }
        }
        sendAll(files, git: git, biggest: biggest)
    }
    #endif

    private(set) var watching: (on: Bool, limit: Int?, folders: Int?) = (true, nil, nil)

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

    var firstKept: Int { sent - recent.count + 1 }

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

    private func send() {
        flush = nil
        guard !working, !stopped, listed else { return }
        gather.sent(at: now())
        let tree = tree, folder = folder, watching = watching
        if everything {
            everything = false
            pending = []
            working = true
            let hashes = hashes, id = id, env = gitEnv
            Task.detached(priority: .utility) { [weak self] in
                guard tree.rootExists else {
                    await self?.done([], missing: true)
                    return
                }
                let git = await Self.learn(tree, env)
                let files = tree.list(cap: Self.fileCap)
                if let hashes, let built = Self.hashTree(files, tree: tree, hashes: hashes) {
                    await self?.done([Self.rootMessage(built, folder: folder, watching: watching, id: id, git: git)], folders: built)
                    return
                }
                let biggest = files == nil ? tree.heaviest(cap: Self.fileCap) : nil
                await self?.done(Self.all(files, folder: folder, watching: watching, git: git, biggest: biggest))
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

    nonisolated static func changed(_ paths: Set<String>, tree: SyncTree, hashes: SyncHashCache) -> [(String, SyncStat?)] {
        var out: [(String, SyncStat?)] = []
        var seen: Set<String> = []
        for relative in paths.sorted() where !tree.ignored(relative) {
            let now = tree.listChecked(at: relative).files
            if now.isEmpty, !(FileManager.default.fileExists(atPath: tree.url(relative).path) && tree.exact(relative)) {
                if seen.insert(relative).inserted { out.append((relative, nil)) }
            }
            for path in now.keys.sorted() where seen.insert(path).inserted { out.append((path, hashes.stat(tree, path) ?? now[path])) }
        }
        return out
    }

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

    var unsettled: Int { pending.count + (working || everything || !listed ? 1 : 0) }
    private var listed = false

    func flushNow() {
        guard let flush, !working else { return }
        flush.cancel()
        self.flush = nil
        send()
    }

    private func done(_ messages: [Data], missing: Bool = false, folders: SyncFolders? = nil) {
        if let folders { self.folders = folders }
        working = false
        listed = true
        guard !stopped else { return }
        if missing { self.missing() }
        messages.forEach(emit)
        guard everything || !pending.isEmpty, flush == nil else { return }
        schedule(gather.delay(at: now()))
    }

    private func sendAll(_ files: [String: SyncStat]?, git: SyncGitFacts, biggest: String?) {
        let folder = folder, watching = watching, id = id, tree = tree
        working = true
        if let hashes {
            Task.detached(priority: .utility) { [weak self] in
                let built = Self.hashTree(files, tree: tree, hashes: hashes)
                let messages =
                    built.map { [Self.rootMessage($0, folder: folder, watching: watching, id: id, git: git)] }
                    ?? Self.all(nil, folder: folder, watching: watching, git: git, biggest: biggest)
                await self?.done(messages, folders: built)
            }
            return
        }
        Task.detached(priority: .utility) { [weak self] in
            let messages = Self.all(files, folder: folder, watching: watching, id: id, git: git, biggest: biggest)
            await self?.done(messages)
        }
    }

    nonisolated static func hashTree(_ files: [String: SyncStat]?, tree: SyncTree, hashes: SyncHashCache) -> SyncFolders? {
        guard let files else { return nil }
        let folders = SyncFolders()
        for path in files.keys { if let stat = hashes.stat(tree, path) { folders.set(path, stat) } }
        return folders
    }

    nonisolated static func rootMessage(
        _ folders: SyncFolders, folder: String, watching: (on: Bool, limit: Int?, folders: Int?), id: String, git: SyncGitFacts? = nil
    ) -> Data {
        message([], folder: folder, all: true, more: false, watching: watching, extra: (["watch": id, "tree": folders.root, "files": folders.count] as [String: Any]).merging(json(git)) { $1 })
    }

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

    nonisolated static let treeMax = 50_000

    nonisolated static func changes(_ paths: Set<String>, tree: SyncTree, folder: String) -> [Data] {
        var entries: [[String: Any]] = []
        var seen: Set<String> = []
        for relative in paths.sorted() where !tree.ignored(relative) {
            let now = tree.listChecked(at: relative).files
            if now.isEmpty, !(FileManager.default.fileExists(atPath: tree.url(relative).path) && tree.exact(relative)) {
                if seen.insert(relative).inserted { entries.append(["p": relative, "gone": true]) }
            }
            for (path, stat) in now where seen.insert(path).inserted { entries.append(entry(path, stat)) }
        }
        return stride(from: 0, to: entries.count, by: piece).map {
            message(Array(entries[$0..<min($0 + piece, entries.count)]), folder: folder, all: false, more: false)
        }
    }

    nonisolated static func all(
        _ files: [String: SyncStat]?, folder: String, watching: (on: Bool, limit: Int?, folders: Int?), id: String? = nil, git: SyncGitFacts? = nil,
        biggest: String? = nil
    ) -> [Data] {
        guard let files else {
            var extra: [String: Any] = ["capped": fileCap]
            if let biggest { extra["biggest"] = biggest }
            return [message([], folder: folder, all: true, more: false, watching: watching, extra: extra)]
        }
        let extra: [String: Any] = id.map { ["watch": $0] } ?? [:]
        let entries = files.keys.sorted().map { entry($0, files[$0]!) }
        var messages: [Data] = []
        var start = 0
        repeat {
            let end = min(start + piece, entries.count)
            let first = start == 0 ? extra.merging(json(git)) { $1 } : extra
            messages.append(message(Array(entries[start..<end]), folder: folder, all: true, more: end < entries.count, watching: watching, extra: first))
            start = end
        } while start < entries.count
        return messages
    }

    nonisolated static func json(_ git: SyncGitFacts?) -> [String: Any] {
        guard let git, let data = try? JSONEncoder().encode(git), let object = try? JSONSerialization.jsonObject(with: data) else { return [:] }
        return ["git": object]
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
private final class Inotify: @unchecked Sendable {
    private let fd: Int32
    private let tree: SyncTree
    private let cap: Int
    private let queue = DispatchQueue(label: "kore-host.sync.inotify")
    private var changed: (@MainActor ([String]) -> Void)?
    private var folders: [Int32: String] = [:]
    private var source: DispatchSourceRead?

    static let defaultCap = 4096

    private static let attrib: UInt32 = 0x4, closeWrite: UInt32 = 0x8, movedFrom: UInt32 = 0x40, movedTo: UInt32 = 0x80
    private static let create: UInt32 = 0x100, delete: UInt32 = 0x200, deleteSelf: UInt32 = 0x400, moveSelf: UInt32 = 0x800
    private static let overflow: UInt32 = 0x4000, ignored: UInt32 = 0x8000, isDir: UInt32 = 0x4000_0000
    private static let onlyDir: UInt32 = 0x0100_0000, dontFollow: UInt32 = 0x0200_0000
    private static let mask = attrib | closeWrite | movedFrom | movedTo | create | delete | deleteSelf | moveSelf | onlyDir | dontFollow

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

    static func limit() -> Int? {
        (try? String(contentsOfFile: "/proc/sys/fs/inotify/max_user_watches", encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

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

    func unpark(client: String, folder: String, id: String?) -> SyncWatch? {
        guard let watch = parkedSyncs.removeValue(forKey: client + "\n" + folder) else { return nil }
        guard let id, watch.id == id else {
            watch.stop()
            return nil
        }
        return watch
    }
}
