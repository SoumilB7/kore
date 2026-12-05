#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// "Restore files too" after a rollback: the files the cut turns changed, put back as they were
// before the cut message. Kore keeps its own copies, not a CLI's (Claude's own rewind deletes what
// it replaces and doesn't look for edits made since). Per turn: in a git repo, the turn's start
// snapshot (`GitSnapshot`, a tree Kore takes anyway for the turn's diff) holds the files as they
// were; anywhere else, the edit tools' own "before" (Claude's `originalFile`, Codex's diff turned
// back) is kept as a copy. Each turn also notes what it left (a hash per file), so a file changed
// since by anyone else is left alone and listed.
//
// One folder per chat (its session) in Kore's Application Support: a `turns.jsonl` of records,
// oldest first, and `blobs/<sha256>` copies, 0600 in 0700 folders. Bounded: the last `maxTurns`
// turns that changed files and `maxBytes` of copies, no copy of a file over `maxFile`; dropped
// when the chat closes. A chat that never rolls back costs only those copies.

/// What one turn did to files, kept for a restore.
public struct TurnFileRecord: Codable, Sendable, Equatable {
    /// The turn's key (`TurnChangeLog`'s): Claude's first assistant message id, Codex's turn id.
    public var key: String
    /// The user message that started it (Claude's uuid for it), when one did.
    public var message: String?
    public var at: Date
    /// The repo and the turn's start tree, when the folder is in one.
    public var git: Git?
    public var files: [File]

    public struct Git: Codable, Sendable, Equatable {
        public var root: String
        public var tree: String
        public init(root: String, tree: String) {
            self.root = root
            self.tree = tree
        }
    }

    public struct File: Codable, Sendable, Equatable {
        /// Absolute.
        public var path: String
        public var before: Before
        /// The SHA-256 of what the turn left; nil when it left no file there.
        public var after: String?
        public init(path: String, before: Before, after: String?) {
            self.path = path
            self.before = before
            self.after = after
        }
    }

    /// The file before the turn.
    public enum Before: Codable, Sendable, Equatable {
        /// There was none.
        case absent
        /// A copy, by its SHA-256 (`blobs/<sha256>`).
        case kept(String)
        /// In the start tree, at this path in the repo.
        case git(String)
        /// Not kept (too large, binary, a diff Kore couldn't turn back).
        case none
    }

    public init(key: String, message: String?, at: Date, git: Git? = nil, files: [File]) {
        self.key = key
        self.message = message
        self.at = at
        self.git = git
        self.files = files
    }
}

/// What a restore would do, or did: per file.
public struct FileRestorePlan: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case changed, made, deleted }
    public enum Skip: String, Codable, Sendable {
        /// Outside the chat's folder.
        case outside
        /// Changed since the turns that are cut (by the owner, another tool, a later turn).
        case changedSince
        /// No copy of it before (too large, binary, or gone).
        case noCopy
        /// Restoring it failed (a Trash or a write that didn't go).
        case failed
    }

    public struct Item: Codable, Sendable, Equatable, Hashable {
        public var path: String
        public var kind: Kind
        public init(path: String, kind: Kind) {
            self.path = path
            self.kind = kind
        }
    }

    public struct Skipped: Codable, Sendable, Equatable, Hashable {
        public var path: String
        public var why: Skip
        public init(path: String, why: Skip) {
            self.path = path
            self.why = why
        }
    }

    public var items: [Item] = []
    public var skipped: [Skipped] = []

    public init(items: [Item] = [], skipped: [Skipped] = []) {
        self.items = items
        self.skipped = skipped
    }

    public var isEmpty: Bool { items.isEmpty && skipped.isEmpty }
}

public enum FileRestore {
    public static let maxTurns = 20
    public static let maxBytes = 50 << 20
    public static let maxFile = 10 << 20

    /// Where the chats' folders go instead: a storyline run's or a test's scratch folder.
    package static let root = HostSetting<URL?>(nil)
    /// Moves a file to the Trash instead of the system's (tests: a folder of their own).
    package static let trasher = HostSetting<(@Sendable (URL) throws -> Void)?>(nil)

    package static var base: URL { root.value ?? KoreFolders.support.appendingPathComponent("file-history", isDirectory: true) }

    public static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// The file's SHA-256 now, read a megabyte at a time (any size, never held whole); nil when
    /// there's no file (or no regular one) there.
    public static func hash(_ path: String) -> String? {
        FileBytes.sha256(URL(fileURLWithPath: path))
    }

    /// The path with its folder resolved (`/var/…` and `/private/var/…` are one file), the file's
    /// own name kept (it may not be there).
    public static func real(_ path: String) -> String {
        (realPath((path as NSString).deletingLastPathComponent) as NSString).appendingPathComponent((path as NSString).lastPathComponent)
    }

    /// Whether `path` is the folder or under it (both resolved, so a symlink out is outside).
    static func inside(_ path: String, _ folder: URL) -> Bool {
        let root = realPath(folder.path)
        return real(path).hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Into the Trash: the system's (macOS), or the freedesktop one (`~/.local/share/Trash`).
    static func trash(_ url: URL) throws {
        if let trasher = trasher.value { return try trasher(url) }
        #if os(macOS)
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        #else
        try FreedesktopTrash.put(url)
        #endif
    }
}

/// A chat's kept turns (one per session), shared by everything in this process using it.
public final class FileHistory: @unchecked Sendable {
    public let session: String
    let folder: URL
    private let lock = NSLock()
    /// The turns a rollback cut, kept until restored or the next rollback (memory only).
    private var cut: [TurnFileRecord] = []

    private static let lock = NSLock()
    private nonisolated(unsafe) static var all: [String: FileHistory] = [:]
    private nonisolated(unsafe) static var swept = false

    /// A chat that never closed (Kore quit, a box gone) doesn't keep its copies for ever: none
    /// past `staleAfter` without a turn.
    static let staleAfter: TimeInterval = 14 * 86400

    static func sweep(_ base: URL, now: Date = .now) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            let log = folder.appendingPathComponent("turns.jsonl")
            let touched = (try? FileManager.default.attributesOfItem(atPath: log.path))?[.modificationDate] as? Date
                ?? (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.modificationDate] as? Date ?? now
            if now.timeIntervalSince(touched) > staleAfter { try? FileManager.default.removeItem(at: folder) }
        }
    }

    public static func of(_ session: String) -> FileHistory {
        lock.withLock {
            if !swept {
                swept = true
                let base = FileRestore.base
                DispatchQueue.global(qos: .utility).async { sweep(base) }
            }
            if let known = all[session] { return known }
            let history = FileHistory(session: session)
            all[session] = history
            return history
        }
    }

    package init(session: String, base: URL = FileRestore.base) {
        self.session = session
        let digest = FileRestore.sha256(Data(session.utf8))
        folder = base.appendingPathComponent(String(digest.prefix(32)), isDirectory: true)
    }

    var log: URL { folder.appendingPathComponent("turns.jsonl") }
    var blobs: URL { folder.appendingPathComponent("blobs", isDirectory: true) }

    // MARK: Keeping

    /// Keeps a copy of `data`, by its hash; nil when it's over `maxFile` or couldn't be made.
    public func keep(_ data: Data) -> String? {
        guard data.count <= FileRestore.maxFile else { return nil }
        let sha = FileRestore.sha256(data)
        return lock.withLock { () -> String? in
            Self.makePrivate(blobs)
            let file = blobs.appendingPathComponent(sha)
            // No copy made (a read-only folder, a full disk): none kept, so a restore lists the file.
            guard FileManager.default.fileExists(atPath: file.path)
                || FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
            else { return nil }
            return sha
        }
    }

    func kept(_ sha: String) -> Data? { FileManager.default.contents(atPath: blobs.appendingPathComponent(sha).path) }

    /// Adds a finished turn (one with no files is kept too: a rollback finds its place by it), then
    /// drops the oldest past the bounds.
    public func append(_ record: TurnFileRecord) {
        lock.withLock {
            var records = read()
            records.append(record)
            write(bounded(records))
        }
    }

    public var records: [TurnFileRecord] { lock.withLock { read() } }

    /// The newest records within the bounds: at most `maxTurns` that changed files and
    /// `maxBytes` of their copies, and at most `maxTurns * 10` in all.
    func bounded(_ records: [TurnFileRecord]) -> [TurnFileRecord] {
        var kept: [TurnFileRecord] = []
        var turns = 0
        var bytes = 0
        var counted: Set<String> = []
        for record in records.reversed() {
            if !record.files.isEmpty {
                var size = 0
                for case .kept(let sha) in record.files.map(\.before) where !counted.contains(sha) {
                    size += blobSize(sha)
                    counted.insert(sha)
                }
                guard turns < FileRestore.maxTurns, bytes + size <= FileRestore.maxBytes else { break }
                turns += 1
                bytes += size
            }
            guard kept.count < FileRestore.maxTurns * 10 else { break }
            kept.append(record)
        }
        return kept.reversed()
    }

    private func blobSize(_ sha: String) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: blobs.appendingPathComponent(sha).path))?[.size] as? Int) ?? 0
    }

    private func read() -> [TurnFileRecord] {
        guard let data = FileManager.default.contents(atPath: log.path) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(TurnFileRecord.self, from: Data($0)) }
    }

    /// Writes the records, then lets go of the copies none of them (nor a cut waiting) needs.
    private func write(_ records: [TurnFileRecord]) {
        Self.makePrivate(folder)
        let encoder = JSONEncoder()
        var data = Data()
        for record in records {
            guard let line = try? encoder.encode(record) else { continue }
            data.append(line)
            data.append(0x0A)
        }
        let temp = folder.appendingPathComponent("turns.jsonl.new")
        // Not written: the log and the copies stay as they were.
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        _ = try? FileManager.default.replaceItemAt(log, withItemAt: temp)
        if !FileManager.default.fileExists(atPath: log.path) { try? FileManager.default.moveItem(at: temp, to: log) }
        var needed: Set<String> = []
        for record in records + cut {
            for case .kept(let sha) in record.files.map(\.before) { needed.insert(sha) }
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: blobs.path)) ?? []
        for name in names where !needed.contains(name) { try? FileManager.default.removeItem(at: blobs.appendingPathComponent(name)) }
    }

    static func makePrivate(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// The chat closed: its turns and copies go.
    public static func drop(_ session: String) {
        of(session).drop()
        lock.withLock { all[session] = nil }
    }

    package func drop() {
        lock.withLock {
            cut = []
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // MARK: Rollback

    /// A rollback took the chat back to before the turn `key` or the message `message` (Claude's
    /// uuid): that turn and every later one leave the log and wait as the cut, for a restore. None
    /// found (it's older than what's kept): no cut, nothing to restore.
    @discardableResult
    public func cut(key: String? = nil, message: String? = nil) -> Bool {
        lock.withLock {
            let records = read()
            guard let at = records.firstIndex(where: { (key != nil && $0.key == key) || (message != nil && $0.message == message) }) else {
                cut = []
                return false
            }
            cut = Array(records[at...])
            write(Array(records[..<at]))
            return cut.contains { !$0.files.isEmpty }
        }
    }

    /// Nothing left to restore (restored, or no longer offered).
    public func forgetCut() {
        lock.withLock {
            cut = []
            write(read())
        }
    }

    var cutRecords: [TurnFileRecord] { lock.withLock { cut } }
    /// A rollback cut turns that changed files, not yet restored.
    public var hasCut: Bool { lock.withLock { cut.contains { !$0.files.isEmpty } } }

    /// What restoring the cut would do now, in `folder`.
    public func plan(in folder: URL) async -> FileRestorePlan {
        await FileRestoreWork(history: self, records: cutRecords, folder: folder).plan().plan
    }

    /// Restores the cut in `folder`: each file checked again just before; what it replaces or
    /// removes goes to the Trash first. The cut is used up.
    /// `trash`: where replaced files go instead of the Trash (tests).
    public func restore(in folder: URL, trash: (@Sendable (URL) throws -> Void)? = nil) async -> FileRestorePlan {
        let work = FileRestoreWork(history: self, records: cutRecords, folder: folder)
        let done = await work.apply(trash: trash)
        forgetCut()
        return done
    }
}

/// One plan's work: per file, the earliest cut turn's "before" and the latest one's "after".
struct FileRestoreWork {
    let history: FileHistory
    let records: [TurnFileRecord]
    let folder: URL

    struct Step {
        var item: FileRestorePlan.Item
        /// What goes back; nil for a file that wasn't there.
        var content: Data?
    }

    /// Each file once, in first-seen order.
    private var files: [(path: String, before: TurnFileRecord.Before, git: TurnFileRecord.Git?, after: String?)] {
        var order: [String] = []
        var first: [String: (TurnFileRecord.Before, TurnFileRecord.Git?)] = [:]
        var last: [String: String?] = [:]
        for record in records {
            for file in record.files {
                if first[file.path] == nil {
                    order.append(file.path)
                    first[file.path] = (file.before, record.git)
                }
                last[file.path] = .some(file.after)
            }
        }
        return order.map { path in (path, first[path]!.0, first[path]!.1, last[path] ?? nil) }
    }

    func plan() async -> (plan: FileRestorePlan, steps: [Step]) {
        var plan = FileRestorePlan()
        var steps: [Step] = []
        for file in files {
            guard FileRestore.inside(file.path, folder) else {
                plan.skipped.append(.init(path: file.path, why: .outside))
                continue
            }
            let now = FileRestore.hash(file.path)
            guard now == file.after else {
                plan.skipped.append(.init(path: file.path, why: .changedSince))
                continue
            }
            let content: Data?
            switch file.before {
            case .absent: content = nil
            case .kept(let sha):
                guard let data = history.kept(sha), FileRestore.sha256(data) == sha else {
                    plan.skipped.append(.init(path: file.path, why: .noCopy))
                    continue
                }
                content = data
            case .git(let inRepo):
                guard let git = file.git, let data = await Self.blob(git, inRepo) else {
                    plan.skipped.append(.init(path: file.path, why: .noCopy))
                    continue
                }
                content = data
            case .none:
                plan.skipped.append(.init(path: file.path, why: .noCopy))
                continue
            }
            let kind: FileRestorePlan.Kind
            switch (content, now) {
            case (nil, nil): continue
            case (nil, _): kind = .made
            case (.some, nil): kind = .deleted
            case (.some(let data), .some(let sha)):
                if FileRestore.sha256(data) == sha { continue }
                kind = .changed
            }
            let item = FileRestorePlan.Item(path: file.path, kind: kind)
            plan.items.append(item)
            steps.append(Step(item: item, content: content))
        }
        return (plan, steps)
    }

    /// The plan made again now and carried out.
    func apply(trash: (@Sendable (URL) throws -> Void)?) async -> FileRestorePlan {
        let (planned, steps) = await plan()
        var done = FileRestorePlan(skipped: planned.skipped)
        for step in steps {
            let url = URL(fileURLWithPath: step.item.path)
            do {
                var mode: Int?
                if FileManager.default.fileExists(atPath: url.path) {
                    mode = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
                    if let trash { try trash(url) } else { try FileRestore.trash(url) }
                }
                if let content = step.content {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try content.write(to: url)
                    if let mode { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
                }
                done.items.append(step.item)
            } catch {
                done.skipped.append(.init(path: step.item.path, why: .failed))
            }
        }
        return done
    }

    /// The file's content in the turn's start tree.
    static func blob(_ git: TurnFileRecord.Git, _ inRepo: String) async -> Data? {
        let root = URL(fileURLWithPath: git.root, isDirectory: true)
        guard let ran = await Git.data(["cat-file", "blob", "\(git.tree):\(inRepo)"], in: root, max: FileCap.gitOutput), ran.status == 0 else { return nil }
        return ran.output
    }
}

// MARK: - A diff turned back

/// A file before a unified diff, from the file after it: what Codex's patch items say, turned
/// back. Nil when the diff doesn't fit the file (it changed again since).
public enum ReverseDiff {
    public static func before(_ after: Data, diff: String) -> Data? {
        let lines = Self.lines(String(decoding: after, as: UTF8.self))
        var out: [String] = []
        var index = 0
        var lastFromOld: Int?
        var text = diff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if text.last == "" { text.removeLast() }
        var i = 0
        while i < text.count {
            let header = text[i]
            i += 1
            guard header.hasPrefix("@@") else { continue }
            guard let start = newStart(header) else { return nil }
            let begin = max(start - 1, 0)
            guard begin >= index, begin <= lines.count else { return nil }
            out += lines[index..<begin]
            index = begin
            lastFromOld = nil
            while i < text.count, !text[i].hasPrefix("@@") {
                let line = text[i]
                i += 1
                guard let mark = line.first else {
                    // An empty context line written without its space.
                    guard index < lines.count, Self.body(lines[index]) == "" else { return nil }
                    out.append(lines[index])
                    lastFromOld = out.count - 1
                    index += 1
                    continue
                }
                let body = String(line.dropFirst())
                switch mark {
                case " ":
                    guard index < lines.count, Self.body(lines[index]) == body else { return nil }
                    out.append(lines[index])
                    lastFromOld = out.count - 1
                    index += 1
                case "+":
                    guard index < lines.count, Self.body(lines[index]) == body else { return nil }
                    index += 1
                    lastFromOld = nil
                case "-":
                    out.append(body + "\n")
                    lastFromOld = out.count - 1
                case "\\":
                    // "\ No newline at end of file": the line before it, if the old file's, ends bare.
                    if let last = lastFromOld, out[last].hasSuffix("\n") { out[last].removeLast() }
                default:
                    return nil
                }
            }
        }
        out += lines[index...]
        return Data(out.joined().utf8)
    }

    /// A path's state before a turn's patches.
    public enum PatchState: Sendable, Equatable {
        case absent
        case content(Data)
        /// A diff that didn't fit the file: not known.
        case unknown
    }

    /// Codex's patch items (each `fileChange`'s `changes`, in the order applied), walked back from
    /// the files as they are now: each path as it was before the first of them, and the paths in
    /// the order first seen. Blocking file IO.
    public static func patches(_ items: [JSONValue]) -> (states: [String: PatchState], order: [String]) {
        let changes = items.flatMap { $0.array ?? [] }
        var order: [String] = []
        var seen: Set<String> = []
        func note(_ path: String) { if seen.insert(path).inserted { order.append(path) } }
        for change in changes {
            guard let path = change["path"]?.string else { continue }
            note(path)
            if let to = change["kind"]?["move_path"]?.string, !to.isEmpty { note(to) }
        }
        var states: [String: PatchState] = [:]
        func now(_ path: String) -> PatchState {
            if let state = states[path] { return state }
            // Past the copy limit it couldn't be kept anyway: it isn't read.
            switch FileBytes.whole(URL(fileURLWithPath: path), cap: FileRestore.maxFile) {
            case .success(let data): return .content(data)
            case .failure(.missing): return .absent
            case .failure: return .unknown
            }
        }
        for change in changes.reversed() {
            guard let path = change["path"]?.string else { continue }
            let diff = change["diff"]?.string ?? ""
            switch change["kind"]?["type"]?.string {
            case "add": states[path] = .absent
            case "delete": states[path] = .content(Data(diff.utf8))
            default:
                let to = change["kind"]?["move_path"]?.string.flatMap { $0.isEmpty ? nil : $0 }
                let after = now(to ?? path)
                if case .content(let data) = after, let before = before(data, diff: diff) {
                    states[path] = .content(before)
                } else {
                    states[path] = .unknown
                }
                if let to { states[to] = .absent }
            }
        }
        return (states, order)
    }

    /// Lines with their endings.
    static func lines(_ text: String) -> [String] {
        var lines: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if character == "\n" {
                lines.append(current)
                current = ""
            }
        }
        if !current.isEmpty { lines.append(current) }
        return lines
    }

    static func body(_ line: String) -> String { line.hasSuffix("\n") ? String(line.dropLast()) : line }

    /// The new file's first line in `@@ -a,b +c,d @@`.
    static func newStart(_ header: String) -> Int? {
        guard let plus = header.firstIndex(of: "+") else { return nil }
        let digits = header[header.index(after: plus)...].prefix { $0.isNumber }
        guard let start = Int(digits) else { return nil }
        // "+c,0": nothing added, the hunk sits after line c.
        let rest = header[header.index(after: plus)...].dropFirst(digits.count)
        if rest.hasPrefix(",0 ") || rest.hasPrefix(",0@") { return start + 1 }
        return start
    }
}

// MARK: - Linux's Trash

/// The freedesktop.org Trash: `$XDG_DATA_HOME/Trash/{files,info}` (`~/.local/share/Trash`).
enum FreedesktopTrash {
    static var home: URL {
        if let data = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !data.isEmpty {
            return URL(fileURLWithPath: data, isDirectory: true).appendingPathComponent("Trash", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/Trash", isDirectory: true)
    }

    static func put(_ url: URL, into trash: URL = home, at date: Date = .now) throws {
        let files = trash.appendingPathComponent("files", isDirectory: true), info = trash.appendingPathComponent("info", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: info, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = url.lastPathComponent
        var chosen = name
        var n = 1
        while FileManager.default.fileExists(atPath: files.appendingPathComponent(chosen).path)
            || FileManager.default.fileExists(atPath: info.appendingPathComponent(chosen + ".trashinfo").path)
        {
            n += 1
            let ext = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
            chosen = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
        }
        let stamp = ISO8601DateFormatter.string(from: date, timeZone: .current, formatOptions: [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate])
        let path = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path
        let entry = "[Trash Info]\nPath=\(path)\nDeletionDate=\(stamp)\n"
        // No entry, no Trash: the file stays where it is and the restore lists it as failed.
        guard FileManager.default.createFile(atPath: info.appendingPathComponent(chosen + ".trashinfo").path, contents: Data(entry.utf8), attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: info.path]) }
        do {
            try FileManager.default.moveItem(at: url, to: files.appendingPathComponent(chosen))
        } catch {
            // Another file system: a copy, then the original goes.
            try FileManager.default.copyItem(at: url, to: files.appendingPathComponent(chosen))
            try FileManager.default.removeItem(at: url)
        }
    }
}
