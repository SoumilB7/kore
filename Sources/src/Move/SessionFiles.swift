import Foundation
import KoreCore

// Read and write session files in pieces: a Codex rollout can be hundreds of MB.
package enum SessionFiles {
    package static func claudeProjects(_ env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let dir = env["CLAUDE_CONFIG_DIR"], !dir.isEmpty { return URL(fileURLWithPath: dir).appendingPathComponent("projects") }
        return home(env).appendingPathComponent(".claude/projects")
    }

    package static func codexSessions(_ env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let dir = env["CODEX_HOME"], !dir.isEmpty { return URL(fileURLWithPath: dir).appendingPathComponent("sessions") }
        return home(env).appendingPathComponent(".codex/sessions")
    }

    static func home(_ env: [String: String]) -> URL {
        if let home = env["HOME"], !home.isEmpty { return URL(fileURLWithPath: home) }
        return URL(fileURLWithPath: NSHomeDirectory())
    }

    // CLIs record the folder's real path (/tmp is /private/tmp on macOS).
    package static func real(_ folder: String) -> String {
        guard let resolved = realpath(folder, nil) else { return folder }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    package struct Found: Sendable, Equatable {
        package var root: URL
        package var files: [String]
        package init(root: URL, files: [String]) {
            self.root = root
            self.files = files
        }
    }

    package static func claude(_ session: String, folder: String, env: [String: String] = ProcessInfo.processInfo.environment) -> Found {
        let root = claudeProjects(env).appendingPathComponent(ClaudeHistory.projectKey(for: URL(fileURLWithPath: folder)))
        var files: [String] = []
        if FileManager.default.fileExists(atPath: root.appendingPathComponent(session + ".jsonl").path) { files.append(session + ".jsonl") }
        files += tree(root, under: session)
        return Found(root: root, files: files)
    }

    package static func codex(_ session: String, known: String? = nil, env: [String: String] = ProcessInfo.processInfo.environment) -> Found {
        let sessions = codexSessions(env)
        if let known, FileManager.default.fileExists(atPath: known) {
            let url = URL(fileURLWithPath: known)
            if known.hasPrefix(sessions.path + "/") { return Found(root: sessions, files: [String(known.dropFirst(sessions.path.count + 1))]) }
            return Found(root: url.deletingLastPathComponent(), files: [url.lastPathComponent])
        }
        let suffix = "-" + session + ".jsonl"
        for year in sorted(sessions) {
            for month in sorted(sessions.appendingPathComponent(year)) {
                for day in sorted(sessions.appendingPathComponent("\(year)/\(month)")) {
                    let dir = sessions.appendingPathComponent("\(year)/\(month)/\(day)")
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                    if let name = names.first(where: { $0.hasSuffix(suffix) }) { return Found(root: sessions, files: ["\(year)/\(month)/\(day)/\(name)"]) }
                }
            }
        }
        return Found(root: sessions, files: [])
    }

    private static func sorted(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted(by: >)
    }

    package static func tree(_ root: URL, under name: String) -> [String] {
        let base = root.appendingPathComponent(name)
        guard let walk = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return [] }
        var files: [String] = []
        let prefix = base.standardizedFileURL.path + "/"
        for case let url as URL in walk {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else { continue }
            files.append(name + "/" + path.dropFirst(prefix.count))
        }
        return files.sorted()
    }

    struct Journal: Codable {
        var root: String
        var files: [Kept]
        struct Kept: Codable {
            var file: String
            var existed: Bool
        }
    }

    static func before(_ ready: URL) -> URL {
        ready.deletingLastPathComponent().appendingPathComponent(ready.lastPathComponent + "-before", isDirectory: true)
    }

    package static func replace(_ files: [String], from ready: URL, into root: URL) throws {
        let fm = FileManager.default
        try restore(ready)
        let saved = before(ready), kept = saved.appendingPathComponent("kept", isDirectory: true)
        let journal = Journal(root: root.path, files: files.map { .init(file: $0, existed: fm.fileExists(atPath: root.appendingPathComponent($0).path)) })
        try fm.createDirectory(at: kept, withIntermediateDirectories: true)
        try JSONEncoder().encode(journal).write(to: saved.appendingPathComponent("journal.json"), options: .atomic)
        do {
            for file in files {
                let target = root.appendingPathComponent(file)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: target.path) { try shift(target, to: kept.appendingPathComponent(file)) }
                try fm.copyItem(at: ready.appendingPathComponent(file), to: target)
            }
        } catch {
            try? restore(ready)
            throw error
        }
    }

    package static func restore(_ ready: URL) throws {
        let saved = before(ready)
        guard FileManager.default.fileExists(atPath: saved.path) else { return }
        if let data = try? Data(contentsOf: saved.appendingPathComponent("journal.json")), let journal = try? JSONDecoder().decode(Journal.self, from: data) {
            let root = URL(fileURLWithPath: journal.root, isDirectory: true)
            for entry in journal.files where plain(entry.file) {
                let keep = saved.appendingPathComponent("kept").appendingPathComponent(entry.file), target = root.appendingPathComponent(entry.file)
                if FileManager.default.fileExists(atPath: keep.path) {
                    try shift(keep, to: target)
                } else if !entry.existed {
                    try? FileManager.default.removeItem(at: target)
                }
            }
        }
        settle(ready)
    }

    package static func settle(_ ready: URL) {
        let saved = before(ready)
        let gone = saved.deletingLastPathComponent().appendingPathComponent(".\(saved.lastPathComponent)-\(UUID().uuidString.prefix(8)).gone")
        guard rename(saved.path, gone.path) == 0 else { return }
        try? FileManager.default.removeItem(at: gone)
    }

    static func shift(_ from: URL, to: URL, renamed: (URL, URL) -> Int32 = { rename($0.path, $1.path) == 0 ? 0 : errno }) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        let code = renamed(from, to)
        guard code != 0 else { return }
        guard code == EXDEV else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        let temp = to.deletingLastPathComponent().appendingPathComponent(".\(to.lastPathComponent).\(getpid()).part")
        try? fm.removeItem(at: temp)
        try fm.copyItem(at: from, to: temp)
        guard rename(temp.path, to.path) == 0 else {
            let failed = errno
            try? fm.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: failed) ?? .EIO)
        }
        try fm.removeItem(at: from)
    }

    static func main(_ files: [String], provider: String) -> String? {
        files.first { provider == ProviderDescriptor.codex.id || !$0.contains("/") }
    }

    package static func intact(_ root: URL, _ files: [String], provider: String) -> Bool {
        guard let main = main(files, provider: provider) else { return false }
        return lastRowParses(root.appendingPathComponent(main))
    }

    static func lastRowParses(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return false }
        var window: UInt64 = 64 * 1024
        while true {
            let start = size > window ? size - window : 0
            guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.read(upToCount: Int(size - start)) else { return false }
            let bytes = [UInt8](data)
            var end = bytes.count
            while end > 0, bytes[end - 1] == 0x0A || bytes[end - 1] == 0x0D { end -= 1 }
            if let newline = bytes[..<end].lastIndex(of: 0x0A) {
                return (try? JSONSerialization.jsonObject(with: Data(bytes[(newline + 1)..<end]))) != nil
            }
            if start == 0 { return end > 0 && (try? JSONSerialization.jsonObject(with: Data(bytes[..<end]))) != nil }
            window *= 4
        }
    }

    package static func digests(_ found: Found) -> [String: String]? {
        var out: [String: String] = [:]
        for file in found.files {
            guard let digest = SyncHash.file(found.root.appendingPathComponent(file), cap: .max) else { return nil }
            out[file] = digest
        }
        return out
    }

    package static func matches(_ root: URL, _ digests: [String: String]) -> Bool {
        digests.allSatisfy { file, digest in plain(file) && SyncHash.file(root.appendingPathComponent(file), cap: .max) == digest }
    }

    package static func bytes(_ found: Found) -> Int64 {
        found.files.reduce(Int64(0)) { sum, path in
            sum + (((try? FileManager.default.attributesOfItem(atPath: found.root.appendingPathComponent(path).path)[.size]) as? NSNumber)?.int64Value ?? 0)
        }
    }

    package static func rewrites(_ path: String) -> Bool { path.hasSuffix(".jsonl") }

    package static func plain(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), path.utf8.count <= 1024, !path.contains("\0"), !path.contains(where: \.isNewline) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

package struct FolderRewrite: Sendable, Equatable {
    package let pairs: [(from: [UInt8], to: [UInt8])]
    package private(set) var ids: (from: [UInt8], to: [UInt8])?
    // A running CLI may be mid-write on its last row (no newline yet); skip it rather than copy it torn.
    var dropsPartial = false

    package static func == (a: FolderRewrite, b: FolderRewrite) -> Bool {
        a.pairs.map(\.from) == b.pairs.map(\.from) && a.pairs.map(\.to) == b.pairs.map(\.to) && a.ids?.from == b.ids?.from
            && a.ids?.to == b.ids?.to && a.dropsPartial == b.dropsPartial
    }

    package init(from: [String], to: String, session old: String, as new: String) {
        self.init(from: from, to: to)
        if old != new { ids = (Array(("\"" + old + "\"").utf8), Array(("\"" + new + "\"").utf8)) }
    }

    package init(from: [String], to: String) {
        var seen: Set<String> = []
        pairs = from.filter { !$0.isEmpty && seen.insert($0).inserted && $0 != to }.map { (Array(Self.escaped($0).utf8), Array(Self.escaped(to).utf8)) }
    }

    // Both CLIs write "/" unescaped inside JSON strings.
    static func escaped(_ path: String) -> String {
        var out = ""
        for scalar in path.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static let key = Array(#""cwd":""#.utf8)

    package func line(_ line: Data) -> Data {
        let moved = folders(line)
        guard let ids else { return moved }
        return Self.values(moved, ids.from, ids.to)
    }

    static func values(_ line: Data, _ from: [UInt8], _ to: [UInt8]) -> Data {
        let bytes = [UInt8](line)
        var out: [UInt8] = []
        var copied = 0
        var at = 0
        while let found = find(from, in: bytes, from: at) {
            at = found + from.count
            guard found > 0, bytes[found - 1] == UInt8(ascii: ":") else { continue }
            if out.isEmpty { out.reserveCapacity(bytes.count + 16) }
            out += bytes[copied..<found]
            out += to
            copied = at
        }
        guard copied > 0 else { return line }
        out += bytes[copied...]
        return Data(out)
    }

    private func folders(_ line: Data) -> Data {
        guard !pairs.isEmpty else { return line }
        let bytes = [UInt8](line)
        var out: [UInt8] = []
        var copied = 0
        var at = 0
        let key = Self.key
        while at + key.count <= bytes.count {
            guard let found = Self.find(key, in: bytes, from: at) else { break }
            let value = found + key.count
            at = value
            for pair in pairs where Self.starts(bytes, at: value, with: pair.from) {
                let end = value + pair.from.count
                guard end < bytes.count, bytes[end] == UInt8(ascii: "\"") || bytes[end] == UInt8(ascii: "/") else { continue }
                if out.isEmpty { out.reserveCapacity(bytes.count + 64) }
                out += bytes[copied..<value]
                out += pair.to
                copied = end
                at = end
                break
            }
        }
        guard copied > 0 else { return line }
        out += bytes[copied...]
        return Data(out)
    }

    private static func find(_ needle: [UInt8], in bytes: [UInt8], from: Int) -> Int? {
        guard from <= bytes.count, needle.count <= bytes.count - from else { return nil }
        return bytes.withUnsafeBufferPointer { buffer -> Int? in
            needle.withUnsafeBufferPointer { pattern -> Int? in
                guard let base = buffer.baseAddress, let p = pattern.baseAddress,
                    let hit = memmem(base + from, buffer.count - from, p, pattern.count)
                else { return nil }
                return base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
            }
        }
    }

    private static func starts(_ bytes: [UInt8], at: Int, with prefix: [UInt8]) -> Bool {
        guard at + prefix.count <= bytes.count else { return false }
        for i in 0..<prefix.count where bytes[at + i] != prefix[i] { return false }
        return true
    }

    @discardableResult
    package func file(_ source: URL, to target: URL) throws -> Int {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).\(getpid()).move")
        FileManager.default.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: temp)
        var written = 0
        do {
            var carry = Data()
            var out = Data()
            func flush(_ force: Bool) throws {
                guard force || out.count >= Self.chunk else { return }
                try output.write(contentsOf: out)
                written += out.count
                out.removeAll(keepingCapacity: true)
            }
            var more = true
            while more {
                try drained {
                    guard let piece = try input.read(upToCount: Self.chunk), !piece.isEmpty else {
                        more = false
                        return
                    }
                    carry.append(piece)
                    var start = carry.startIndex
                    while let newline = carry[start...].firstIndex(of: 0x0A) {
                        out.append(line(carry[start..<newline]))
                        out.append(0x0A)
                        start = newline + 1
                        try flush(false)
                    }
                    carry = Data(carry[start...])
                }
            }
            if !carry.isEmpty, !(dropsPartial && (try? JSONSerialization.jsonObject(with: carry)) == nil) { out.append(line(carry)) }
            try flush(true)
            try output.close()
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        if rename(temp.path, target.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return written
    }

    static let chunk = 256 * 1024

    private func drained(_ body: () throws -> Void) throws {
        #if canImport(Darwin)
        try autoreleasepool(invoking: body)
        #else
        try body()
        #endif
    }

    @discardableResult
    package func files(_ files: [String], from source: URL, to target: URL, renamed: (String) -> String = { $0 }) throws -> Int {
        var written = 0
        for path in files where SessionFiles.plain(path) {
            let from = source.appendingPathComponent(path), to = target.appendingPathComponent(renamed(path))
            if SessionFiles.rewrites(path) {
                written += try file(from, to: to)
            } else {
                try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                if FileManager.default.contentsEqual(atPath: from.path, andPath: to.path) { continue }
                try? FileManager.default.removeItem(at: to)
                try FileManager.default.copyItem(at: from, to: to)
                written += ((try? FileManager.default.attributesOfItem(atPath: to.path)[.size]) as? Int) ?? 0
            }
        }
        return written
    }
}
