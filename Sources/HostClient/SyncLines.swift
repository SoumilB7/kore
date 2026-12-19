import Foundation
import KoreCore

enum SyncLines {
    static func line(_ path: String, _ stat: SyncStat) -> String {
        "\(path)\t\(stat.size)\t\(stat.mtime)" + (stat.hash.map { "\t" + $0 } ?? "") + "\n"
    }

    static func parse(_ line: Substring) -> (String, SyncStat)? {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count == 3 || parts.count == 4, let size = Int64(parts[1]), let mtime = Int64(parts[2]) else { return nil }
        return (String(parts[0]), SyncStat(size: size, mtime: mtime, hash: parts.count == 4 && !parts[3].isEmpty ? String(parts[3]) : nil))
    }


    static func before(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }
    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

    @discardableResult
    static func sortNow(_ file: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sort")
        process.arguments = ["-o", file.path, file.path]
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        process.qualityOfService = .utility
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    final class Reader {
        private let handle: FileHandle?
        private var buffer = Data()
        private var done = false
        private(set) var failed: Bool

        init(_ url: URL) {
            handle = try? FileHandle(forReadingFrom: url)
            failed = handle == nil && FileManager.default.fileExists(atPath: url.path)
        }
        deinit { try? handle?.close() }

        func next() -> (String, SyncStat)? {
            while true {
                if let end = buffer.firstIndex(of: 10) {
                    let line = String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...end)
                    if let entry = SyncLines.parse(Substring(line)) { return entry }
                    continue
                }
                var more: Data?
                if !done, let handle {
                    do { more = try handle.read(upToCount: 64 * 1024) } catch { failed = true }
                }
                guard let more, !more.isEmpty else {
                    done = true
                    if buffer.isEmpty { return nil }
                    let line = String(decoding: buffer, as: UTF8.self)
                    buffer = Data()
                    return SyncLines.parse(Substring(line))
                }
                buffer.append(more)
            }
        }
    }

    final class Writer {
        let url: URL
        private let handle: FileHandle?
        private var buffer = Data()
        private(set) var failed: Bool

        init(_ url: URL) {
            self.url = url
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try? FileHandle(forWritingTo: url)
            failed = handle == nil
        }

        func write(_ path: String, _ stat: SyncStat) { raw(SyncLines.line(path, stat)) }

        func raw(_ text: String) {
            buffer.append(Data(text.utf8))
            if buffer.count > 64 * 1024 { flush() }
        }

        private func flush() {
            do { try handle?.write(contentsOf: buffer) } catch { failed = true }
            buffer = Data()
        }

        func close() {
            flush()
            do { try handle?.close() } catch { failed = true }
        }
    }
}

package final class SyncManifest: @unchecked Sendable {
    package let url: URL

    package init(url: URL) { self.url = url }

    package var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    func lookup(_ paths: Set<String>) -> (found: [String: SyncStat], count: Int) {
        var found: [String: SyncStat] = [:]
        var count = 0
        let reader = SyncLines.Reader(url)
        while let (path, stat) = reader.next() {
            count += 1
            guard !paths.isEmpty else { continue }
            if paths.contains(path) {
                found[path] = stat
                continue
            }
            var folder = Substring(path)
            while let slash = folder.lastIndex(of: "/") {
                folder = folder[..<slash]
                if paths.contains(String(folder)) {
                    found[path] = stat
                    break
                }
            }
        }
        return (found, count)
    }

    func apply(_ changes: [String: SyncStat?]) {
        guard !changes.isEmpty else { return }
        let sorted = changes.keys.sorted(by: SyncLines.before)
        let next = url.appendingPathExtension("new")
        let writer = SyncLines.Writer(next)
        let reader = SyncLines.Reader(url)
        var i = 0
        func emitChanges(before path: String?) {
            while i < sorted.count, path.map({ SyncLines.before(sorted[i], $0) }) ?? true {
                if let stat = changes[sorted[i]] ?? nil { writer.write(sorted[i], stat) }
                i += 1
            }
        }
        while let (path, stat) = reader.next() {
            emitChanges(before: path)
            if i < sorted.count, SyncLines.same(sorted[i], path) {
                if let changed = changes[sorted[i]] ?? nil { writer.write(path, changed) }
                i += 1
            } else {
                writer.write(path, stat)
            }
        }
        emitChanges(before: nil)
        writer.close()
        guard !writer.failed, !reader.failed else {
            try? FileManager.default.removeItem(at: next)
            return
        }
        replace(with: next)
    }

    func folders() -> SyncFolders {
        let folders = SyncFolders()
        let reader = SyncLines.Reader(url)
        while let (path, stat) = reader.next() { folders.set(path, stat) }
        return folders
    }

    func replace(with file: URL) {
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: file)
        if !exists { try? FileManager.default.moveItem(at: file, to: url) }
    }
}
