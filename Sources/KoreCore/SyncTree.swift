import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// rsync from macOS keeps modification times in whole seconds only.
package struct SyncStat: Codable, Sendable, Equatable, Hashable {
    package var size: Int64
    package var mtime: Int64
    package var hash: String?

    package init(size: Int64, mtime: Int64, hash: String? = nil) {
        self.size = size
        self.mtime = mtime
        self.hash = hash
    }

    package static func same(_ a: SyncStat?, _ b: SyncStat?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        if let x = a.hash, let y = b.hash { return a.size == b.size && x == y }
        return a.size == b.size && a.mtime == b.mtime
    }
}

package enum ShellQuote {
    package static func single(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

package enum SyncPath {
    package static func valid(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/"), path.utf8.count <= 4096 else { return false }
        guard !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    package static func isLanding(_ name: some StringProtocol) -> Bool {
        guard name.hasPrefix(".") else { return false }
        if name.hasPrefix(".kore-copy-") { return true }
        guard let range = name.range(of: ".kore-", options: .backwards) else { return false }
        let token = name[range.upperBound...]
        return token.count == 8 && token.allSatisfy(\.isHexDigit)
    }

    package static func inLanding(_ path: String) -> Bool { path.split(separator: "/").contains { isLanding($0) } }
}

package final class SyncTree: @unchecked Sendable {
    package let root: URL
    private let lock = NSLock()
    private var rules: [String: RuleSet] = [:]
    private var folderVerdicts: [String: Bool] = [:]
    private static let verdictsMax = 200_000
    private var git = SyncGitFacts()
    private var trackedFiles: Set<String> = []
    private var trackedFolders: Set<String> = []

    package static let skipped: Set<String> = [".git", ".build", ".DS_Store"]

    package static let overrides = ".koresync"

    static let noisyFolders: Set<String> = [
        "node_modules", "venv", "target", "build", "dist", "DerivedData", ".next", ".nuxt", ".turbo", ".parcel-cache", ".gradle", ".cache", ".sass-cache",
        "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox", ".venv",
    ]
    static let noisySuffixes = [".log", ".tmp", ".temp", ".swp", ".swo", ".pyc", "~"]

    package static func noisy(_ name: String, isDirectory dir: Bool) -> Bool {
        if dir { return noisyFolders.contains(name) }
        return name == "Thumbs.db" || name.hasPrefix(".#") || noisySuffixes.contains { name.hasSuffix($0) }
    }

    package let caseless: Bool

    package init(root: URL) {
        self.root = root.standardizedFileURL
        #if canImport(Darwin)
        caseless = (try? root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames != true
        #else
        caseless = false
        #endif
    }

    package func exact(_ relative: String) -> Bool {
        guard caseless else { return true }
        var folder = ""
        for part in relative.split(separator: "/") {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url(folder).path)) ?? []
            guard names.contains(String(part)) else { return false }
            folder = folder.isEmpty ? String(part) : folder + "/" + part
        }
        return true
    }

    var facts: SyncGitFacts { lock.withLock { git } }

    @discardableResult
    package func use(_ facts: SyncGitFacts) -> Bool {
        guard facts != self.facts else { return false }
        var folders: Set<String> = []
        for path in facts.tracked {
            var at = path
            while let slash = at.lastIndex(of: "/") {
                at = String(at[..<slash])
                guard folders.insert(at).inserted else { break }
            }
        }
        let files = Set(facts.tracked)
        lock.withLock {
            (git, trackedFiles, trackedFolders) = (facts, files, folders)
            rules = [:]
            folderVerdicts = [:]
        }
        return true
    }

    private func tracked(_ relative: String, dir: Bool) -> Bool {
        lock.withLock { dir ? trackedFolders.contains(relative) : trackedFiles.contains(relative) }
    }

    private struct Entry {
        let path: String
        let info: Glue.Info
        let dir: Bool
        let inside: Bool
    }

    private func entries(_ folder: String, inside: Bool, sorted: Bool = false) -> (entries: [Entry], complete: Bool)? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url(folder).path) else { return nil }
        var out: [Entry] = []
        var complete = true
        for name in sorted ? names.sorted() : names {
            let relative = folder.isEmpty ? name : folder + "/" + name
            var info = Glue.statInfo()
            guard lstat(url(relative).path, &info) == 0 else {
                if errno != ENOENT { complete = false }
                continue
            }
            let dir = isDirectory(info)
            guard !Self.skipped.contains(name), !SyncPath.isLanding(name) else { continue }
            let ruled = inside || ignoredHere(relative, isDirectory: dir)
            guard !ruled || tracked(relative, dir: dir) else { continue }
            out.append(Entry(path: relative, info: info, dir: dir, inside: ruled))
        }
        return (out, complete)
    }

    package func heaviest(cap: Int) -> String? {
        var counts: [String: Int] = [:]
        var total = 0
        var queue: [(String, Bool)] = [("", false)]
        walking: while let (folder, inside) = queue.popLast() {
            for entry in entries(folder, inside: inside)?.entries ?? [] {
                if entry.dir {
                    queue.append((entry.path, entry.inside))
                } else if isRegular(entry.info) {
                    total += 1
                    var at = entry.path
                    while let slash = at.lastIndex(of: "/") {
                        at = String(at[..<slash])
                        counts[at, default: 0] += 1
                    }
                    if total >= cap { break walking }
                }
            }
        }
        var best = ""
        while true {
            let prefix = best.isEmpty ? "" : best + "/", within = best.isEmpty ? total : counts[best] ?? 0
            let child = counts.filter { $0.key.hasPrefix(prefix) && !$0.key.dropFirst(prefix.count).contains("/") }.max { $0.value < $1.value }
            guard let child, best.isEmpty || child.value * 2 >= within else { break }
            best = child.key
        }
        return best.isEmpty ? nil : best
    }

    package func list() -> [String: SyncStat] {
        var out: [String: SyncStat] = [:]
        walk("", into: &out)
        return out
    }

    @discardableResult
    package func each(_ visit: (String, SyncStat) -> Void) -> Bool { walk("", visit) }

    package func scan(fileCap: Int, folderCap: Int) -> (files: [String: SyncStat]?, folders: [String], folderCount: Int) {
        var files: [String: SyncStat] = [:]
        var over = false
        var folders = [""]
        var count = 1
        var queue: [(String, Bool)] = [("", false)]
        while let (folder, inside) = queue.popLast() {
            for entry in entries(folder, inside: inside)?.entries ?? [] {
                if entry.dir {
                    count += 1
                    if folders.count < folderCap { folders.append(entry.path) }
                    queue.append((entry.path, entry.inside))
                } else if isRegular(entry.info) {
                    if files.count >= fileCap { over = true } else { files[entry.path] = Self.stat(of: entry.info) }
                }
            }
            if over { break }
        }
        return (over ? nil : files, folders, count)
    }

    package var rootExists: Bool {
        var info = Glue.statInfo()
        return Glue.follow(root.path, &info) == 0 && isDirectory(info)
    }

    package func list(cap: Int) -> [String: SyncStat]? {
        var out: [String: SyncStat] = [:]
        var over = false
        walk("") { path, stat in
            if out.count >= cap { over = true } else { out[path] = stat }
        }
        return over ? nil : out
    }

    package func subfolders(_ relative: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url(relative).path)) ?? []
        return names.compactMap { name in
            let child = relative.isEmpty ? name : relative + "/" + name
            var info = Glue.statInfo()
            return lstat(url(child).path, &info) == 0 && isDirectory(info) ? child : nil
        }
    }

    package func plain(_ relative: String) -> Bool {
        guard SyncPath.valid(relative) else { return false }
        var path = ""
        for part in relative.split(separator: "/").dropLast() {
            path = path.isEmpty ? String(part) : path + "/" + part
            var info = Glue.statInfo()
            guard lstat(url(path).path, &info) == 0 else { return true }
            guard isDirectory(info) else { return false }
        }
        return true
    }

    package func listChecked(at relative: String) -> (files: [String: SyncStat], complete: Bool) {
        var out: [String: SyncStat] = [:]
        if relative.isEmpty {
            let complete = walk("") { out[$0] = $1 }
            return (out, complete)
        }
        guard plain(relative), !ignored(relative), exact(relative) else { return ([:], true) }
        var info = Glue.statInfo()
        guard lstat(url(relative).path, &info) == 0 else { return ([:], errno == ENOENT || errno == ENOTDIR) }
        if isDirectory(info) {
            let complete = walk(relative, inside: folderIgnored(relative)) { out[$0] = $1 }
            return (out, complete)
        }
        return (isRegular(info) ? [relative: Self.stat(of: info)] : [:], true)
    }

    private func absentFolder(_ relative: String) -> Bool {
        var info = Glue.statInfo()
        return lstat(url(relative).path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }


    package func identity(_ relative: String) -> (stat: SyncStat, inode: UInt64, nanos: Int64)? {
        var info = Glue.statInfo()
        guard lstat(url(relative).path, &info) == 0, isRegular(info) else { return nil }
        #if canImport(Darwin)
        let nanos = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        #else
        let nanos = Int64(info.st_mtim.tv_sec) * 1_000_000_000 + Int64(info.st_mtim.tv_nsec)
        #endif
        return (Self.stat(of: info), UInt64(info.st_ino), nanos)
    }

    package func stat(_ relative: String) -> SyncStat? {
        guard plain(relative), !ignored(relative), exact(relative) else { return nil }
        var info = Glue.statInfo()
        guard lstat(url(relative).path, &info) == 0, isRegular(info) else { return nil }
        return Self.stat(of: info)
    }

    package func url(_ relative: String) -> URL { relative.isEmpty ? root : root.appendingPathComponent(relative) }

    package func relative(_ path: String) -> String? {
        let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
        if path == root.path { return "" }
        guard path.hasPrefix(base) else { return nil }
        return String(path.dropFirst(base.count))
    }

    private func walk(_ folder: String, into out: inout [String: SyncStat]) {
        walk(folder) { out[$0] = $1 }
    }

    @discardableResult
    private func walk(_ folder: String, inside: Bool = false, _ visit: (String, SyncStat) -> Void) -> Bool {
        guard let (list, read) = entries(folder, inside: inside, sorted: true) else { return absentFolder(folder) }
        var complete = read
        for entry in list {
            if entry.dir {
                if !walk(entry.path, inside: entry.inside, visit) { complete = false }
            } else if isRegular(entry.info) {
                visit(entry.path, Self.stat(of: entry.info))
            }
        }
        return complete
    }

    package func ignored(_ relative: String) -> Bool {
        guard !relative.isEmpty else { return false }
        let name = relative.split(separator: "/").last.map(String.init) ?? relative
        if Self.skipped.contains(name) || SyncPath.isLanding(name) { return true }
        let dir = isDirectoryNow(relative)
        if tracked(relative, dir: dir) { return false }
        if let slash = relative.lastIndex(of: "/"), folderIgnored(String(relative[..<slash])) { return true }
        return ignoredHere(relative, isDirectory: dir)
    }

    private func folderIgnored(_ folder: String) -> Bool {
        if folder.isEmpty { return false }
        if let known = lock.withLock({ folderVerdicts[folder] }) { return known }
        let parent = folder.lastIndex(of: "/").map { String(folder[..<$0]) } ?? ""
        let verdict = folderIgnored(parent) || ignoredHere(folder, isDirectory: true)
        lock.withLock {
            if folderVerdicts.count >= Self.verdictsMax { folderVerdicts = [:] }
            folderVerdicts[folder] = verdict
        }
        return verdict
    }

    package func forget(_ relative: String) {
        if relative == Self.overrides {
            lock.withLock {
                rules.removeValue(forKey: Self.overridesKey)
                folderVerdicts = [:]
            }
            return
        }
        guard relative == ".gitignore" || relative.hasSuffix("/.gitignore") else { return }
        let folder = relative == ".gitignore" ? "" : String(relative.dropLast("/.gitignore".count))
        lock.withLock {
            rules.removeValue(forKey: folder)
            folderVerdicts = [:]
        }
    }

    package func forgetAll() {
        lock.withLock {
            rules = [:]
            folderVerdicts = [:]
        }
    }

    private func ignoredHere(_ relative: String, isDirectory dir: Bool) -> Bool {
        let name = relative.split(separator: "/").last.map(String.init) ?? relative
        if Self.skipped.contains(name) || SyncPath.isLanding(name) { return true }
        var verdict = Self.noisy(name, isDirectory: dir)
        var folders = [""]
        var walked = ""
        for part in relative.split(separator: "/").dropLast() {
            walked = walked.isEmpty ? String(part) : walked + "/" + part
            folders.append(walked)
        }
        for folder in folders {
            let set = rules(in: folder)
            guard !set.isEmpty else { continue }
            let inside = folder.isEmpty ? relative : String(relative.dropFirst(folder.count + 1))
            if let said = set.verdict(inside, name: name, isDirectory: dir) { verdict = said }
        }
        if let said = rules(in: "", file: Self.overrides).verdict(relative, name: name, isDirectory: dir) { verdict = said }
        return verdict
    }

    private static let overridesKey = "\u{0}" + overrides

    private func rules(in folder: String, file: String = ".gitignore") -> RuleSet {
        let key = file == Self.overrides ? Self.overridesKey : folder
        if let known = lock.withLock({ rules[key] }) { return known }
        let text = (try? String(contentsOf: url(folder).appendingPathComponent(file), encoding: .utf8)) ?? ""
        let below = file == Self.overrides ? "" : lock.withLock { git.rules[folder] } ?? ""
        let read = RuleSet(Self.parse(below + "\n" + text))
        lock.withLock { rules[key] = read }
        return read
    }

    struct RuleSet: Sendable {
        let rules: [Rule]
        private var byName: [String: [Int]] = [:]
        private var byPath: [String: [Int]] = [:]
        private var patterns: [Int] = []

        package init(_ rules: [Rule]) {
            self.rules = rules
            for (i, rule) in rules.enumerated() {
                if rule.pattern.contains(where: { "*?[\\".contains($0) }) {
                    patterns.append(i)
                } else if rule.anchored {
                    byPath[rule.pattern, default: []].append(i)
                } else {
                    byName[rule.pattern, default: []].append(i)
                }
            }
        }

        var isEmpty: Bool { rules.isEmpty }

        package func verdict(_ inside: String, name: String, isDirectory dir: Bool) -> Bool? {
            var last = -1
            for i in byName[name] ?? [] where i > last && (dir || !rules[i].folderOnly) { last = i }
            for i in byPath[inside] ?? [] where i > last && (dir || !rules[i].folderOnly) { last = i }
            for i in patterns.reversed() where i > last {
                if rules[i].matches(inside, name: name, isDirectory: dir) {
                    last = i
                    break
                }
            }
            return last < 0 ? nil : !rules[last].negated
        }
    }

    package static func parse(_ text: String) -> [Rule] {
        text.split(whereSeparator: \.isNewline).compactMap { Rule(String($0)) }
    }

    package struct Rule: Sendable {
        let pattern: String
        let negated: Bool
        let folderOnly: Bool
        let anchored: Bool

        init?(_ line: String) {
            var text = line
            while text.hasSuffix(" "), !text.hasSuffix("\\ ") { text.removeLast() }
            guard !text.isEmpty, !text.hasPrefix("#") else { return nil }
            negated = text.hasPrefix("!")
            if negated { text.removeFirst() }
            if text.hasPrefix("\\") { text.removeFirst() }
            folderOnly = text.hasSuffix("/")
            if folderOnly { text.removeLast() }
            anchored = text.contains("/")
            if text.hasPrefix("/") { text.removeFirst() }
            guard !text.isEmpty else { return nil }
            pattern = text
        }

        func matches(_ inside: String, name: String, isDirectory: Bool) -> Bool {
            if folderOnly && !isDirectory { return false }
            if !anchored { return Self.match(pattern, name, slashes: true) }
            if pattern.hasPrefix("**/") {
                let rest = String(pattern.dropFirst(3))
                var tail = inside
                while true {
                    if Self.match(rest, tail, slashes: !rest.contains("**")) { return true }
                    guard let slash = tail.firstIndex(of: "/") else { return false }
                    tail = String(tail[tail.index(after: slash)...])
                }
            }
            return Self.match(pattern, inside, slashes: !pattern.contains("**"))
        }

        static func match(_ pattern: String, _ text: String, slashes: Bool) -> Bool {
            fnmatch(pattern, text, slashes ? FNM_PATHNAME : 0) == 0
        }
    }

    private func isDirectoryNow(_ relative: String) -> Bool {
        var info = Glue.statInfo()
        return lstat(url(relative).path, &info) == 0 && isDirectory(info)
    }

    private func isDirectory(_ info: Glue.Info) -> Bool { (info.st_mode & S_IFMT) == S_IFDIR }
    private func isRegular(_ info: Glue.Info) -> Bool { (info.st_mode & S_IFMT) == S_IFREG }

    private static func stat(of info: Glue.Info) -> SyncStat {
        #if canImport(Darwin)
        SyncStat(size: Int64(info.st_size), mtime: Int64(info.st_mtimespec.tv_sec))
        #else
        SyncStat(size: Int64(info.st_size), mtime: Int64(info.st_mtim.tv_sec))
        #endif
    }
}

private enum Glue {
    typealias Info = stat
    static func statInfo() -> Info { Info() }
    static func follow(_ path: String, _ info: inout Info) -> Int32 { stat(path, &info) }
}
