#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

public struct TurnFileRecord: Codable, Sendable, Equatable {
    public var key: String
    public var message: String?
    public var at: Date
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
        public var path: String
        public var before: Before
        public var after: String?
        public init(path: String, before: Before, after: String?) {
            self.path = path
            self.before = before
            self.after = after
        }
    }

    public enum Before: Codable, Sendable, Equatable {
        case absent
        case kept(String)
        case git(String)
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

public struct FileRestorePlan: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case changed, made, deleted }
    public enum Skip: String, Codable, Sendable {
        case outside
        case changedSince
        case noCopy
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
    static let maxTurns = 20
    public static let maxBytes = 50 << 20
    static let maxFile = 10 << 20

    package static let root = HostSetting<URL?>(nil)
    package static let trasher = HostSetting<(@Sendable (URL) throws -> Void)?>(nil)

    package static var base: URL { root.value ?? KoreFolders.support.appendingPathComponent("file-history", isDirectory: true) }

    public static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    public static func hash(_ path: String) -> String? {
        FileBytes.sha256(URL(fileURLWithPath: path))
    }

    public static func real(_ path: String) -> String {
        (realPath((path as NSString).deletingLastPathComponent) as NSString).appendingPathComponent((path as NSString).lastPathComponent)
    }

    static func inside(_ path: String, _ folder: URL) -> Bool {
        let root = realPath(folder.path)
        return real(path).hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    static func trash(_ url: URL) throws {
        if let trasher = trasher.value { return try trasher(url) }
        #if os(macOS)
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        #else
        try FreedesktopTrash.put(url)
        #endif
    }
}

public final class FileHistory: @unchecked Sendable {
    public let session: String
    let folder: URL
    private let lock = NSLock()
    private var cut: [TurnFileRecord] = []

    private static let lock = NSLock()
    private nonisolated(unsafe) static var all: [String: FileHistory] = [:]
    private nonisolated(unsafe) static var swept = false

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

    public func keep(_ data: Data) -> String? {
        guard data.count <= FileRestore.maxFile else { return nil }
        let sha = FileRestore.sha256(data)
        return lock.withLock { () -> String? in
            Self.makePrivate(blobs)
            let file = blobs.appendingPathComponent(sha)
            guard FileManager.default.fileExists(atPath: file.path)
                || FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
            else { return nil }
            return sha
        }
    }

    func kept(_ sha: String) -> Data? { FileManager.default.contents(atPath: blobs.appendingPathComponent(sha).path) }

    public func append(_ record: TurnFileRecord) {
        lock.withLock {
            var records = read()
            records.append(record)
            write(bounded(records))
        }
    }

    public var records: [TurnFileRecord] { lock.withLock { read() } }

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

    public func forgetCut() {
        lock.withLock {
            cut = []
            write(read())
        }
    }

    var cutRecords: [TurnFileRecord] { lock.withLock { cut } }
    public var hasCut: Bool { lock.withLock { cut.contains { !$0.files.isEmpty } } }

    public func plan(in folder: URL) async -> FileRestorePlan {
        await FileRestoreWork(history: self, records: cutRecords, folder: folder).plan().plan
    }

    public func restore(in folder: URL, trash: (@Sendable (URL) throws -> Void)? = nil) async -> FileRestorePlan {
        let work = FileRestoreWork(history: self, records: cutRecords, folder: folder)
        let done = await work.apply(trash: trash)
        forgetCut()
        return done
    }
}

struct FileRestoreWork {
    let history: FileHistory
    let records: [TurnFileRecord]
    let folder: URL

    struct Step {
        var item: FileRestorePlan.Item
        var content: Data?
    }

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

    static func blob(_ git: TurnFileRecord.Git, _ inRepo: String) async -> Data? {
        let root = URL(fileURLWithPath: git.root, isDirectory: true)
        guard let ran = await Git.data(["cat-file", "blob", "\(git.tree):\(inRepo)"], in: root, max: FileCap.gitOutput), ran.status == 0 else { return nil }
        return ran.output
    }
}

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
                    if let last = lastFromOld, out[last].hasSuffix("\n") { out[last].removeLast() }
                default:
                    return nil
                }
            }
        }
        out += lines[index...]
        return Data(out.joined().utf8)
    }

    public enum PatchState: Sendable, Equatable {
        case absent
        case content(Data)
        case unknown
    }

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

    static func newStart(_ header: String) -> Int? {
        guard let plus = header.firstIndex(of: "+") else { return nil }
        let digits = header[header.index(after: plus)...].prefix { $0.isNumber }
        guard let start = Int(digits) else { return nil }
        let rest = header[header.index(after: plus)...].dropFirst(digits.count)
        if rest.hasPrefix(",0 ") || rest.hasPrefix(",0@") { return start + 1 }
        return start
    }
}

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
        guard FileManager.default.createFile(atPath: info.appendingPathComponent(chosen + ".trashinfo").path, contents: Data(entry.utf8), attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: info.path]) }
        do {
            try FileManager.default.moveItem(at: url, to: files.appendingPathComponent(chosen))
        } catch {
            try FileManager.default.copyItem(at: url, to: files.appendingPathComponent(chosen))
            try FileManager.default.removeItem(at: url)
        }
    }
}
