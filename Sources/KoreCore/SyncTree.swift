import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A synced file as both ends compare it: its size and modification time in whole seconds (rsync
/// from macOS keeps whole seconds only), and (0.3.14) its content's SHA-256 where one was read.
package struct SyncStat: Codable, Sendable, Equatable, Hashable {
    package var size: Int64
    package var mtime: Int64
    /// Base64 SHA-256 of the bytes (`SyncHash`); nil when not read (an older box, a file past
    /// `SyncHash.cap`).
    package var hash: String?

    package init(size: Int64, mtime: Int64, hash: String? = nil) {
        self.size = size
        self.mtime = mtime
        self.hash = hash
    }

    /// The same file as far as a sync can tell: the same bytes when both hashes are known (a file
    /// touched but not changed is the same), else the same size and time.
    package static func same(_ a: SyncStat?, _ b: SyncStat?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        if let x = a.hash, let y = b.hash { return a.size == b.size && x == y }
        return a.size == b.size && a.mtime == b.mtime
    }
}

/// One word for a POSIX shell: single-quoted, any `'` inside closed, escaped and reopened. Every
/// name that reaches a shell on a box (a remote command, rsync's remote path) goes through this.
package enum ShellQuote {
    package static func single(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

/// A synced path as either end may send it: relative, each part a plain name (no empty, `.` or
/// `..` part), no control characters. Anything else is dropped where it arrives.
package enum SyncPath {
    package static func valid(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/"), path.utf8.count <= 4096 else { return false }
        guard !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// A name a carry gives what it lands on its way (hidden): `.kore-copy-…`, or
    /// `.<name>.kore-<8 hex>` (`LinkFiles.copyLanding`). A sync never lists, carries or deletes
    /// one: it's a copy under way, or one a stopped carry left.
    package static func isLanding(_ name: some StringProtocol) -> Bool {
        guard name.hasPrefix(".") else { return false }
        if name.hasPrefix(".kore-copy-") { return true }
        guard let range = name.range(of: ".kore-", options: .backwards) else { return false }
        let token = name[range.upperBound...]
        return token.count == 8 && token.allSatisfy(\.isHexDigit)
    }

    /// The path is a landing or inside one.
    package static func inLanding(_ path: String) -> Bool { path.split(separator: "/").contains { isLanding($0) } }
}

/// The files a folder's two-way sync carries, and the ones it leaves alone: `.git/`, `.build/`,
/// `node_modules/`, `.DS_Store`, a carry's landing (`SyncPath.isLanding`), the noisy files
/// (`noisy`: logs, temp files, build output, common caches), and what each folder's `.gitignore`
/// names (patterns with `*`, `?`, `[…]`, `**`, a leading `/` or a `/` inside anchoring to that
/// folder, a trailing `/` for folders only, `!` taking a name back; the last match wins). The
/// root's `.koresync`, in the same form, is read last: `!build/` there syncs a noisy name after
/// all, for that folder. Both ends of a sync read the same rules, so what one end lists is what
/// the other expects. Only regular files are carried.
package final class SyncTree: @unchecked Sendable {
    package let root: URL
    private let lock = NSLock()
    /// Each folder's `.gitignore` rules, by its path from the root ("" for the root), read once.
    private var rules: [String: RuleSet] = [:]
    /// Whether each folder met so far is left out (it, or a folder above it), by its path from
    /// the root: a path is then judged by its own name alone, not every folder's rules again for
    /// each part above it. Cleared when any `.gitignore` changes.
    private var folderVerdicts: [String: Bool] = [:]
    private static let verdictsMax = 200_000

    package static let skipped: Set<String> = [".git", ".build", "node_modules", ".DS_Store"]

    /// The file at the root whose rules come last: what a folder takes back from (or adds to) the
    /// default skips.
    package static let overrides = ".koresync"

    /// Folders left out by default: build output and common caches.
    package static let noisyFolders: Set<String> = [
        "build", "dist", "DerivedData", ".next", ".nuxt", ".turbo", ".parcel-cache", ".gradle", ".cache", ".sass-cache",
        "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox", ".venv",
    ]
    /// Files left out by default: logs, temp and swap files, compiled Python.
    package static let noisySuffixes = [".log", ".tmp", ".temp", ".swp", ".swo", ".pyc", "~"]

    /// Left out unless a rule takes it back: a noisy folder, or a log, temp or editor's swap file.
    package static func noisy(_ name: String, isDirectory dir: Bool) -> Bool {
        if dir { return noisyFolders.contains(name) }
        return name == "Thumbs.db" || name.hasPrefix(".#") || noisySuffixes.contains { name.hasSuffix($0) }
    }

    /// The root's volume finds `Foo` for `foo` (APFS by default): a name is there only when it is,
    /// exactly, in its folder's list.
    package let caseless: Bool

    package init(root: URL) {
        self.root = root.standardizedFileURL
        #if canImport(Darwin)
        caseless = (try? root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames != true
        #else
        caseless = false
        #endif
    }

    /// Each part of the path is in its folder's list as written (always, on a volume that minds
    /// case).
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

    // MARK: Listing

    /// Every carried file under the root, by its path from the root.
    package func list() -> [String: SyncStat] {
        var out: [String: SyncStat] = [:]
        walk("", into: &out)
        return out
    }

    /// Every carried file under the root, one at a time (nothing kept).
    package func each(_ visit: (String, SyncStat) -> Void) { walk("", visit) }

    /// One walk: every carried file (nil past `fileCap`: a list cut short is never used) and the
    /// carried real folders, the root's "" first (counted past `folderCap`, listed up to it).
    package func scan(fileCap: Int, folderCap: Int) -> (files: [String: SyncStat]?, folders: [String], folderCount: Int) {
        var files: [String: SyncStat] = [:]
        var over = false
        var folders = [""]
        var count = 1
        var queue = [""]
        while let folder = queue.popLast() {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url(folder).path)) ?? []
            for name in names {
                let relative = folder.isEmpty ? name : folder + "/" + name
                var info = Glue.statInfo()
                guard lstat(url(relative).path, &info) == 0 else { continue }
                let dir = isDirectory(info)
                guard !ignoredHere(relative, isDirectory: dir) else { continue }
                if dir {
                    count += 1
                    if folders.count < folderCap { folders.append(relative) }
                    queue.append(relative)
                } else if isRegular(info) {
                    if files.count >= fileCap { over = true } else { files[relative] = Self.stat(of: info) }
                }
            }
            if over { break }
        }
        return (over ? nil : files, folders, count)
    }

    /// The root is there and is a folder.
    package var rootExists: Bool {
        var info = Glue.statInfo()
        return Glue.follow(root.path, &info) == 0 && isDirectory(info)
    }

    /// Every carried file, up to `cap` of them: nil past it (a list cut short is never used).
    package func list(cap: Int) -> [String: SyncStat]? {
        var out: [String: SyncStat] = [:]
        var over = false
        walk("") { path, stat in
            if out.count >= cap { over = true } else { out[path] = stat }
        }
        return over ? nil : out
    }

    /// The real folders right inside a folder (no links), by path from the root.
    package func subfolders(_ relative: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url(relative).path)) ?? []
        return names.compactMap { name in
            let child = relative.isEmpty ? name : relative + "/" + name
            var info = Glue.statInfo()
            return lstat(url(child).path, &info) == 0 && isDirectory(info) ? child : nil
        }
    }

    /// The path's folders above it are real folders inside the root: none is a symlink or a
    /// file. Nothing is read or written through a link.
    package func plain(_ relative: String) -> Bool {
        guard SyncPath.valid(relative) else { return false }
        var path = ""
        for part in relative.split(separator: "/").dropLast() {
            path = path.isEmpty ? String(part) : path + "/" + part
            var info = Glue.statInfo()
            // Not there yet: nothing below it is either, and a copy makes it a folder.
            guard lstat(url(path).path, &info) == 0 else { return true }
            guard isDirectory(info) else { return false }
        }
        return true
    }

    /// The carried files at and under `relative` (a file, or a folder's whole tree), as they are now.
    package func list(at relative: String) -> [String: SyncStat] {
        guard !relative.isEmpty else { return list() }
        guard plain(relative), !ignored(relative), exact(relative) else { return [:] }
        var info = Glue.statInfo()
        guard lstat(url(relative).path, &info) == 0 else { return [:] }
        if isDirectory(info) {
            var out: [String: SyncStat] = [:]
            walk(relative, into: &out)
            return out
        }
        return isRegular(info) ? [relative: Self.stat(of: info)] : [:]
    }

    /// One file's stat; nil when it isn't there, isn't a regular file, or isn't carried.
    /// A regular file's stat, inode and modification time in nanoseconds (what `SyncHashCache`
    /// keys a hash by); nil for anything else.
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

    /// A path inside the root as a path from it; nil outside it.
    package func relative(_ path: String) -> String? {
        let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
        if path == root.path { return "" }
        guard path.hasPrefix(base) else { return nil }
        return String(path.dropFirst(base.count))
    }

    private func walk(_ folder: String, into out: inout [String: SyncStat]) {
        walk(folder) { out[$0] = $1 }
    }

    private func walk(_ folder: String, _ visit: (String, SyncStat) -> Void) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url(folder).path)) ?? []
        for name in names.sorted() {
            let relative = folder.isEmpty ? name : folder + "/" + name
            var info = Glue.statInfo()
            guard lstat(url(relative).path, &info) == 0 else { continue }
            let dir = isDirectory(info)
            guard !ignoredHere(relative, isDirectory: dir) else { continue }
            if dir {
                walk(relative, visit)
            } else if isRegular(info) {
                visit(relative, Self.stat(of: info))
            }
        }
    }

    // MARK: Rules

    /// Whether a path is left out: by the fixed names, or a `.gitignore` here or above, or a
    /// folder above it being left out.
    package func ignored(_ relative: String) -> Bool {
        guard !relative.isEmpty else { return false }
        guard let slash = relative.lastIndex(of: "/") else { return ignoredHere(relative, isDirectory: isDirectoryNow(relative)) }
        if folderIgnored(String(relative[..<slash])) { return true }
        return ignoredHere(relative, isDirectory: isDirectoryNow(relative))
    }

    /// Whether a folder is left out, by its own rules or a folder's above it: each folder judged
    /// once (kept), so a path costs its own name's rules, however deep and however many paths.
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

    /// A `.gitignore` changed: its rules are read again on next use.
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

    /// Every `.gitignore` is read again on next use.
    package func forgetAll() {
        lock.withLock {
            rules = [:]
            folderVerdicts = [:]
        }
    }

    /// The path alone (its folders above already let through).
    private func ignoredHere(_ relative: String, isDirectory dir: Bool) -> Bool {
        let name = relative.split(separator: "/").last.map(String.init) ?? relative
        if Self.skipped.contains(name) || SyncPath.isLanding(name) { return true }
        var verdict = Self.noisy(name, isDirectory: dir)
        // From the root down: a deeper folder's rule comes later, so it wins.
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

    /// The cache key of the root's `.koresync` (no folder's path has a NUL).
    private static let overridesKey = "\u{0}" + overrides

    private func rules(in folder: String, file: String = ".gitignore") -> RuleSet {
        let key = file == Self.overrides ? Self.overridesKey : folder
        if let known = lock.withLock({ rules[key] }) { return known }
        let text = (try? String(contentsOf: url(folder).appendingPathComponent(file), encoding: .utf8)) ?? ""
        let read = RuleSet(Self.parse(text))
        lock.withLock { rules[key] = read }
        return read
    }

    /// One `.gitignore`'s rules, the plain names and paths among them (most of a long file) found
    /// by lookup, the patterns tried in turn: the last that matches wins, as in git.
    package struct RuleSet: Sendable {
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

        /// Left out (true), taken back (false), or no rule matches (nil).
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

    /// One `.gitignore` line.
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

        /// `inside`: the path from the rule's folder; `name`: its last part.
        func matches(_ inside: String, name: String, isDirectory: Bool) -> Bool {
            if folderOnly && !isDirectory { return false }
            if !anchored { return Self.match(pattern, name, slashes: true) }
            if pattern.hasPrefix("**/") {
                // Any depth: the rest against the path and each of its tails.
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

        /// fnmatch: `slashes` keeps `*` from crossing a `/` (a `**` pattern lets it).
        static func match(_ pattern: String, _ text: String, slashes: Bool) -> Bool {
            fnmatch(pattern, text, slashes ? FNM_PATHNAME : 0) == 0
        }
    }

    // MARK: Stat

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
    /// stat(2), following a link (the root may be one).
    static func follow(_ path: String, _ info: inout Info) -> Int32 { stat(path, &info) }
}
