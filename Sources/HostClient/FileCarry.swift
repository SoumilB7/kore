import Foundation
import KoreCore
import LinkProtocol

package enum FilePlace: Hashable, Sendable {
    case mac(String)
    case box(alias: String, path: String)

    package var path: String {
        switch self {
        case .mac(let path), .box(_, let path): path
        }
    }

    package var alias: String? {
        if case .box(let alias, _) = self { return alias }
        return nil
    }

    package var name: String { (path as NSString).lastPathComponent }

    package var parent: FilePlace { with((path as NSString).deletingLastPathComponent) }

    package func child(_ name: String) -> FilePlace { with(path == "/" ? "/" + name : path + "/" + name) }

    package func with(_ path: String) -> FilePlace {
        switch self {
        case .mac: .mac(path)
        case .box(let alias, _): .box(alias: alias, path: path)
        }
    }

    package func sameDevice(_ other: FilePlace) -> Bool { alias == other.alias }

    package func within(_ other: FilePlace) -> Bool { sameDevice(other) && LinkFiles.inside(path, other.path) }

    package var device: String { alias.map(NodeNames.name) ?? "this Mac" }
}

package enum CarryRoute: String, Sendable, Equatable, CaseIterable {
    case macRename
    case macCopy
    case boxRename
    case boxCopy
    case macToBox, boxToMac
    case boxToBox

    package static func pick(from source: FilePlace, into folder: FilePlace, move: Bool) -> CarryRoute {
        switch (source, folder) {
        case (.mac, .mac): move ? .macRename : .macCopy
        case (.box(let a, _), .box(let b, _)) where a == b: move ? .boxRename : .boxCopy
        case (.mac, .box): .macToBox
        case (.box, .mac): .boxToMac
        case (.box, .box): .boxToBox
        }
    }

    package var crossDevice: Bool { [.macToBox, .boxToMac, .boxToBox].contains(self) }

    package var renames: Bool { self == .macRename || self == .boxRename }
}

package struct CarryCount: Equatable, Sendable, Codable {
    package var files: Int
    package var bytes: Int64
    package var dir: Bool

    package init(files: Int, bytes: Int64, dir: Bool) {
        self.files = files
        self.bytes = bytes
        self.dir = dir
    }

    package static func mac(_ path: String) -> CarryCount? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        var count = CarryCount(files: 0, bytes: 0, dir: false)
        func add(_ info: stat) {
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                count.files += 1
                count.bytes += Int64(info.st_size)
            case S_IFLNK: count.files += 1
            default: break
            }
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            add(info)
            return count
        }
        count.dir = true
        var queue = [path]
        while let folder = queue.popLast() {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                var child = stat()
                guard lstat(folder + "/" + name, &child) == 0 else { continue }
                if child.st_mode & S_IFMT == S_IFDIR { queue.append(folder + "/" + name) } else { add(child) }
            }
        }
        return count
    }
}

struct CarryStamp: Equatable, Sendable, Codable {
    var count: CarryCount
    var newest: Int64?
    var inode: UInt64?

    static func mac(_ path: String) -> CarryStamp? {
        guard let count = CarryCount.mac(path) else { return nil }
        var root = stat()
        guard lstat(path, &root) == 0 else { return nil }
        func ns(_ info: stat) -> Int64 { Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec) }
        var newest = ns(root)
        var queue = root.st_mode & S_IFMT == S_IFDIR ? [path] : []
        while let folder = queue.popLast() {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                var child = stat()
                guard lstat(folder + "/" + name, &child) == 0 else { continue }
                newest = max(newest, ns(child))
                if child.st_mode & S_IFMT == S_IFDIR { queue.append(folder + "/" + name) }
            }
        }
        return CarryStamp(count: count, newest: newest, inode: UInt64(root.st_ino))
    }
}

@MainActor
package struct CarryBox {
    package let alias: String
    package let files: any BoxFileSource
    package let ssh: SyncBox?

    package init(alias: String, files: any BoxFileSource, ssh: SyncBox?) {
        self.alias = alias
        self.files = files
        self.ssh = ssh
    }

    package var reachable: Bool { (files as? HostConnection)?.isOnline ?? true }

    package func listing(_ root: String) async -> Set<String>? {
        guard files.fsOps2 else { return nil }
        return (try? await files.find(root).get()) ?? nil
    }

    func removeLanding(_ path: String) async {
        guard files.fsOps2 else { return HostLog.note(alias, "carry landing kept", BoxRequests.unanswered(files)) }
        _ = await files.trashLanding(path)
    }
}

package struct CarryItem: Sendable, Equatable {
    package var source: FilePlace
    package var name: String
    package var replace: Bool

    package init(source: FilePlace, name: String? = nil, replace: Bool = false) {
        self.source = source
        self.name = name ?? source.name
        self.replace = replace
    }
}

struct CarryWhy: Error, Equatable, ExpressibleByStringInterpolation {
    package let text: String
    package init(_ text: String) { self.text = text }
    package init(stringLiteral text: String) { self.text = text }
}

package struct CarryOutcome: Sendable, Equatable {
    package var landed: [FilePlace] = []
    package var failure: String?
    package var cancelled = false
    package var paused = false
    package var interrupted = false

    package init(landed: [FilePlace] = [], failure: String? = nil, cancelled: Bool = false) {
        self.landed = landed
        self.failure = failure
        self.cancelled = cancelled
    }

    package var resumable: Bool { paused || interrupted }
}

@MainActor
package final class FileCarry {
    package let items: [CarryItem]
    package let folder: FilePlace
    package let move: Bool
    package let boxes: [String: CarryBox]
    package private(set) var journal: CarryJournal
    package let journals: CarryJournals?
    package var id: UUID { journal.id }
    package private(set) var bytes: Int64 = 0
    package var total: Int64 { totalBytes }
    package var fraction: Double? { totalBytes > 0 && bytes > 0 ? min(1, Double(bytes) / Double(totalBytes)) : nil }
    package var onProgress: (@MainActor () -> Void)?
    package private(set) var note: String?

    private func noted(_ text: String?) {
        guard note != text else { return }
        note = text
        onProgress?()
    }
    package private(set) var steps: [String] = []
    package var tick: Duration = .milliseconds(250)
    package var pollEvery: Duration = .seconds(2)
    package var saveEvery: TimeInterval = 5
    var rsyncTimeout = 60
    package var measure: (@MainActor (FilePlace) async -> Int64?)?
    package private(set) var polls = 0
    package private(set) var cancelled = false
    package private(set) var paused = false
    package private(set) var interrupted = false
    package private(set) var counts: [CarryCount?] = []
    package var passes = 3
    private let spawn = Spawn()
    private let meter = CarryMeter()
    private var boxCopy: BoxCopyRun?
    private var totalBytes: Int64 = 0
    private var doneBytes: Int64 = 0
    private var floor: Int64 = 0
    private var legBase: Int64 = 0
    private var halve = false
    private var saved = Date.distantPast
    private var began = Date()
    private let resuming: Bool

    package convenience init(items: [CarryItem], into folder: FilePlace, move: Bool, boxes: [String: CarryBox], journals: CarryJournals? = nil) {
        self.init(journal: CarryJournal(items: items, into: folder, move: move), boxes: boxes, journals: journals, resuming: false)
    }

    package convenience init(resuming journal: CarryJournal, boxes: [String: CarryBox], journals: CarryJournals? = nil) {
        self.init(journal: journal, boxes: boxes, journals: journals, resuming: true)
    }

    package init(journal: CarryJournal, boxes: [String: CarryBox], journals: CarryJournals?, resuming: Bool) {
        self.journal = journal
        self.items = journal.items.map(\.carry)
        self.folder = journal.folder
        self.move = journal.move
        self.boxes = boxes
        self.journals = journals
        self.resuming = resuming
    }

    package func cancel() {
        cancelled = true
        stopRunning()
    }

    package func pause() {
        paused = true
        journal.state = .paused
        stopRunning()
        save()
    }

    package func interrupt() {
        interrupted = true
        stopRunning()
        save()
    }

    private func stopRunning() {
        spawn.stop()
        boxCopy?.cancel()
    }

    var macTrash: @Sendable (String) throws -> Void = { try FileManager.default.trashItem(at: URL(fileURLWithPath: $0), resultingItemURL: nil) }

    package func route(_ item: CarryItem) -> CarryRoute { CarryRoute.pick(from: item.source, into: folder, move: move) }

    private enum Stop: Error {
        case failed(String)
        case interrupted(String)
    }

    private func stop(_ why: String) -> Stop {
        boxes.values.contains { !$0.reachable } ? .interrupted(why) : .failed(why)
    }

    private func halted() -> Stop? {
        if cancelled { return .failed("Cancelled") }
        if paused { return .interrupted("Paused") }
        if interrupted { return .interrupted("Interrupted") }
        return nil
    }

    package func run() async -> CarryOutcome {
        var outcome = CarryOutcome(landed: journal.landed)
        journal.state = .running
        journal.failure = nil
        save()
        began = Date()
        log("carry-start", level: .debug, ["mode": move ? "move" : "copy", "items": String(items.count), "resumed": resuming ? String(journal.done) : nil])
        if let why = await checkFolder() { return await end(outcome, stop(why)) }
        var counts: [CarryCount] = []
        for (index, entry) in journal.items.enumerated() {
            let item = entry.carry
            if index < journal.done || (index == journal.done && journal.placed), let known = entry.count {
                counts.append(known)
                continue
            }
            if let why = Self.refusal(item, into: folder) { return await end(outcome, .failed(why)) }
            if route(item).renames {
                counts.append(CarryCount(files: 0, bytes: 0, dir: false))
                continue
            }
            switch await count(item.source) {
            case .success(let count):
                counts.append(count)
                journal.items[index].count = count
            case .failure(let why): return await end(outcome, stop(why.text))
            }
        }
        totalBytes = counts.reduce(0) { $0 + $1.bytes }
        self.counts = zip(items, counts).map { route($0.0).renames ? nil : $0.1 }
        doneBytes = counts.prefix(journal.done).reduce(0) { $0 + $1.bytes }
        floor = min(max(journal.bytes, doneBytes), totalBytes)
        bytes = floor
        journal.total = totalBytes
        journal.bytes = bytes
        save()
        let files = counts.dropFirst(journal.done).reduce(0) { $0 + $1.files }
        if files >= 1000 { note = "Reading \(files.formatted()) files…" }
        onProgress?()
        for index in journal.done..<items.count {
            if let halt = halted() { return await end(outcome, halt) }
            let item = items[index]
            let count = counts[index]
            let result = route(item).renames ? await rename(index) : await copy(index, count: count)
            switch result {
            case .success(let landed):
                outcome.landed.append(landed)
                journal.landed.append(landed)
            case .failure(let stop): return await end(outcome, stop)
            }
            journal.done = index + 1
            journal.placed = false
            doneBytes += count.bytes
            if bytes < doneBytes {
                bytes = doneBytes
                journal.bytes = bytes
                onProgress?()
            }
            save()
        }
        return await end(outcome, nil)
    }

    private func end(_ outcome: CarryOutcome, _ stop: Stop?) async -> CarryOutcome {
        var outcome = outcome
        guard let stop else {
            journal.state = .done
            journals?.remove(id)
            removeMacStaging()
            logEnd("done")
            return outcome
        }
        if cancelled {
            outcome.cancelled = true
            outcome.failure = "Cancelled"
            await discard()
            logEnd("cancelled")
            return outcome
        }
        let why: String
        switch stop {
        case .failed(let text), .interrupted(let text): why = text
        }
        outcome.failure = why
        journal.failure = why
        if paused {
            outcome.paused = true
            journal.state = .paused
        } else if case .interrupted = stop {
            outcome.interrupted = true
            journal.state = .running
        } else if interrupted {
            outcome.interrupted = true
            journal.state = .running
        } else {
            journal.state = .failed
        }
        if journal.state == .failed, steps.isEmpty, journal.done == 0 {
            journals?.remove(id)
        } else {
            save()
        }
        logEnd(journal.state.rawValue)
        return outcome
    }

    package func discard() async {
        for index in journal.done..<items.count where !route(items[index]).renames {
            if index == journal.done, journal.placed { continue }
            let staged = journal.landing(index)
            await remove(staged)
            if route(items[index]) == .boxCopy { await remove(staged.with(LinkFiles.copyLanding(staged.path))) }
        }
        removeMacStaging()
        journals?.remove(id)
    }

    package static func refusal(_ item: CarryItem, into folder: FilePlace) -> String? {
        if folder.within(item.source) { return "\(item.source.name) can't go inside itself." }
        if item.name.isEmpty || item.name.contains("/") || item.name == "." || item.name == ".." || item.name.contains("\0") {
            return "\(item.name) isn't a name."
        }
        if case .box = item.source, !Self.plain(item.source.path) { return "\(item.source.path) isn't a path Kore takes." }
        if case .box = folder, !Self.plain(folder.path) { return "\(folder.path) isn't a path Kore takes." }
        return nil
    }

    package static func plain(_ path: String) -> Bool {
        guard LinkFiles.plainPath(path), path != "/", LinkFiles.normalised(path) == path else { return false }
        return !path.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f }
    }

    private func save() {
        guard let journals else { return }
        journal.updated = Date()
        journals.save(journal)
        saved = Date()
    }

    private func checkpoint() {
        if Date().timeIntervalSince(saved) >= saveEvery { save() }
    }

    private func log(_ event: String, level: KoreLog.Level = .info, _ fields: KeyValuePairs<String, String?>) {
        HostLog.event(alias, event, level: level, [(key: "id", value: shortId)] + fields.map { (key: $0.key, value: $0.value) })
    }

    private func logEnd(_ result: String) {
        let files = counts.compactMap { $0 }.reduce(0) { $0 + $1.files }
        HostLog.event(alias, "carry", level: result == "done" || result == "cancelled" ? .info : .warn, [
            "id": shortId, "mode": move ? "move" : "copy", "files": String(files), "bytes": String(bytes),
            "dur_ms": String(Int(Date().timeIntervalSince(began) * 1000)), "result": result,
        ])
    }

    private var alias: String { folder.alias ?? items.lazy.compactMap(\.source.alias).first ?? "mac" }
    private var shortId: String { String(id.uuidString.prefix(8)).lowercased() }  // not a short id

    private var macStaging: URL {
        journals?.staging(id) ?? FileManager.default.temporaryDirectory.appendingPathComponent("kore-carry-" + id.uuidString.lowercased(), isDirectory: true)
    }

    private func removeMacStaging() { try? FileManager.default.removeItem(at: macStaging) }

    private func checkFolder() async -> String? {
        switch folder {
        case .mac(let path):
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue ? nil : "\(folder.name) isn't a folder on this Mac."
        case .box(let alias, let path):
            guard let box = boxes[alias] else { return "\(NodeNames.name(alias)) can't be reached." }
            guard Self.plain(path) else { return "\(path) isn't a path Kore takes." }
            switch await box.files.count(path) {
            case .success(let count): return count.dir ? nil : "\(folder.name) isn't a folder on \(NodeNames.name(alias))."
            case .failure(let why): return why.message
            }
        }
    }

    private func count(_ place: FilePlace) async -> Result<CarryCount, CarryWhy> {
        switch place {
        case .mac(let path):
            let found = await Task.detached(priority: .userInitiated) { CarryCount.mac(path) }.value
            return found.map { .success($0) } ?? .failure("\(place.name) isn't there any more.")
        case .box(let alias, let path):
            guard let box = boxes[alias] else { return .failure("\(NodeNames.name(alias)) can't be reached.") }
            return await box.files.count(path).mapError { CarryWhy($0.message) }
        }
    }

    private func rename(_ index: Int) async -> Result<FilePlace, Stop> {
        let item = items[index]
        let target = folder.child(item.name)
        if let aside = journal.items[index].aside, await exists(aside), !(await exists(item.source)) {
            steps.append("put back \(item.name)")
            if case .failure(let why) = await rename(aside, to: item.source) { return .failure(stop(why.text)) }
        }
        setAside(index, nil)
        if item.source == target { return .success(target) }
        steps.append("rename \(item.name)")
        guard item.replace else { return await rename(item.source, to: target).mapError { stop($0.text) } }
        let aside = folder.child(Self.hidden(item.name))
        setAside(index, aside)
        if case .failure(let why) = await rename(item.source, to: aside) {
            setAside(index, nil)
            return .failure(stop(why.text))
        }
        if case .failure(let why) = await trash(target) {
            if case .success = await rename(aside, to: item.source) { setAside(index, nil) }
            return .failure(stop(why.text))
        }
        steps.append("trash \(target.name)")
        switch await rename(aside, to: target) {
        case .success(let placed):
            setAside(index, nil)
            return .success(placed)
        case .failure(let why):
            if case .success = await rename(aside, to: item.source) { setAside(index, nil) }
            return .failure(stop(why.text))
        }
    }

    private func setAside(_ index: Int, _ aside: FilePlace?) {
        guard journal.items[index].aside != aside else { return }
        journal.items[index].aside = aside
        save()
    }

    private func stamp(_ place: FilePlace) async -> CarryStamp? {
        switch place {
        case .mac(let path):
            return await Task.detached(priority: .userInitiated) { CarryStamp.mac(path) }.value
        case .box(let alias, let path):
            guard let box = boxes[alias], case .success(let count) = await box.files.count(path) else { return nil }
            var stamp = CarryStamp(count: count)
            if !count.dir, case .success(let read) = await box.files.read(path, max: 1) { stamp.newest = read.stamp?.mtime }
            return stamp
        }
    }

    private func unchanged(_ index: Int) async -> Bool {
        guard let kept = journal.items[index].stamp else { return true }
        return await stamp(items[index].source) == kept
    }

    private func keptBoth(_ item: CarryItem) -> Stop {
        .failed("\(item.name) changed after it was copied, so both are kept: the copy in \(folder.name) and the newer original.")
    }

    private func rename(_ from: FilePlace, to: FilePlace) async -> Result<FilePlace, CarryWhy> {
        switch (from, to) {
        case (.mac(let a), .mac(let b)):
            guard !FileManager.default.fileExists(atPath: b) else { return .failure("\(to.name) is already there.") }
            let moved = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    try FileManager.default.moveItem(atPath: a, toPath: b)
                    return nil
                } catch { return error.localizedDescription }
            }.value
            return moved.map { .failure(CarryWhy($0)) } ?? .success(to)
        case (.box(let alias, let a), .box(_, let b)):
            guard let box = boxes[alias] else { return .failure("\(NodeNames.name(alias)) can't be reached.") }
            return await box.files.rename(a, to: b).map { _ in to }.mapError { CarryWhy($0.message) }
        default:
            return .failure("Not on one device.")
        }
    }

    private func copy(_ index: Int, count: CarryCount) async -> Result<FilePlace, Stop> {
        let item = items[index]
        let route = route(item)
        let staged = journal.landing(index)
        let target = folder.child(item.name)
        if index == journal.done, journal.placed {
            steps.append("verify \(item.name)")
            switch await self.count(target) {
            case .success(let there) where there == count:
                if move, !(await unchanged(index)) { return .failure(keptBoth(item)) }
                return await trashSource(item, target)
            case .success: return .failure(.failed("\(item.name) on \(folder.device) doesn't match its original any more, so the original stayed."))
            case .failure(let why): return .failure(stop(why.text))
            }
        }
        var whole = false
        let fresh = await stamp(item.source)
        if resuming, case .success(let there) = await self.count(staged) {
            whole = there == count && (journal.items[index].stamp == nil || journal.items[index].stamp == fresh)
            steps.append("resume \(item.name)")
        } else {
            steps.append("copy \(item.name)")
        }
        if !whole || journal.items[index].stamp == nil {
            journal.items[index].stamp = fresh
            save()
        }
        var pass = 0
        while true {
            pass += 1
            if !whole, let stop = await transfer(index, item.source, to: staged, route: route, count: count) { return .failure(stop) }
            if let halt = halted() { return .failure(halt) }
            steps.append("verify \(item.name)")
            let source: Result<CarryCount, CarryWhy> = if pass == 1 { .success(count) } else { await self.count(item.source) }
            guard case .success(let expected) = source else { return .failure(stop("\(item.name) isn't there any more.")) }
            switch await self.count(staged) {
            case .success(let copied) where copied == expected:
                whole = true
            case .success(let copied):
                log("carry-verify", level: .warn, [
                    "item": String(index), "attempt": String(pass), "files": "\(copied.files)/\(expected.files)", "bytes": "\(copied.bytes)/\(expected.bytes)",
                ])
                await logDifference(item.source, staged)
                let rsyncs = [.macToBox, .boxToMac, .boxToBox].contains(route)
                if rsyncs, pass < passes {
                    whole = false
                    continue
                }
                return .failure(.failed(Self.mismatch(item.name, on: folder.device, copied: copied, expected: expected)))
            case .failure(let why): return .failure(stop(why.text))
            }
            break
        }
        log("carry-verify", level: .debug, ["item": String(index), "ok": "yes", "files": String(count.files), "bytes": String(count.bytes)])
        if item.replace, await exists(target) {
            if case .failure(let why) = await trash(target) { return .failure(stop(why.text)) }
            steps.append("trash \(target.name)")
        }
        if case .failure(let why) = await rename(staged, to: target) { return .failure(stop(why.text)) }
        journal.placed = true
        save()
        try? FileManager.default.removeItem(at: macStaging.appendingPathComponent(journal.items[index].token))
        if move, !(await unchanged(index)) { return .failure(keptBoth(item)) }
        return await trashSource(item, target)
    }

    package static func mismatch(_ name: String, on device: String, copied: CarryCount, expected: CarryCount) -> String {
        let what = copied.files != expected.files ? "\(copied.files) of \(expected.files) files"
            : copied.bytes != expected.bytes ? "\(copied.bytes) of \(expected.bytes) bytes" : "a file where a folder is"
        return "The copy of \(name) on \(device) didn't match: \(what). Nothing was moved; Retry goes on from it."
    }

    private func trashSource(_ item: CarryItem, _ target: FilePlace) async -> Result<FilePlace, Stop> {
        guard move else { return .success(target) }
        steps.append("trash \(item.source.name)")
        guard case .failure(let why) = await trash(item.source) else { return .success(target) }
        if case .interrupted(let text) = stop(why.text) { return .failure(.interrupted(text)) }
        if !(await exists(item.source)) { return .success(target) }
        return .failure(.failed("Copied \(item.name), but its original stayed: \(why.text)"))
    }

    private func transfer(_ index: Int, _ source: FilePlace, to staged: FilePlace, route: CarryRoute, count: CarryCount) async -> Stop? {
        switch route {
        case .macCopy:
            let (from, to) = (source.path, staged.path)
            let why = await metering(landing: staged) {
                await Task.detached(priority: .userInitiated) { () -> String? in
                    try? FileManager.default.removeItem(atPath: to)
                    do {
                        try FileManager.default.copyItem(atPath: from, toPath: to)
                        return nil
                    } catch { return error.localizedDescription }
                }.value
            }
            return why.map { .failed($0) }
        case .boxCopy:
            guard let alias = source.alias, let box = boxes[alias] else { return stop("\(source.device) can't be reached.") }
            if resuming, await exists(staged) { await remove(staged) }
            let meter = meter
            let run = BoxCopyRun { done, _ in meter.set(done) }
            boxCopy = run
            defer { boxCopy = nil }
            if cancelled || paused || interrupted { run.cancel() }
            let result = await metering { await box.files.copy(source.path, to: staged.path, run: run, resume: true) }
            if case .failure(let why) = result {
                log("carry-copy", level: .warn, ["item": String(index), "result": "failed"])
                return why.message.contains("needs an update") ? .failed(why.message) : .interrupted(why.message)
            }
            return nil
        case .macToBox:
            guard let alias = staged.alias, let ssh = boxes[alias]?.ssh else { return .failed("\(staged.device) has no way to copy files: no KoreNet link, no SSH alias.") }
            return await rsync(ssh, source.path + (count.dir ? "/" : ""), ssh.spec(staged.path), landing: staged, dir: count.dir)
        case .boxToMac:
            guard let alias = source.alias, let ssh = boxes[alias]?.ssh else { return .failed("\(source.device) has no way to copy files: no KoreNet link, no SSH alias.") }
            return await rsync(ssh, ssh.spec(source.path + (count.dir ? "/" : "")), staged.path, landing: staged, dir: count.dir)
        case .boxToBox:
            guard let a = source.alias, let b = staged.alias else { return .failed("Not a copy between boxes.") }
            if await direct(index, from: a, source.path + (count.dir ? "/" : ""), to: b, staged, dir: count.dir) { return nil }
            if let halt = halted() { return halt }
            guard let from = boxes[a]?.ssh, let to = boxes[b]?.ssh else {
                return .failed("\(source.device) or \(staged.device) has no way to copy files: no KoreNet link, no SSH alias.")
            }
            let between = macStaging.appendingPathComponent(journal.items[index].token).path
            try? FileManager.default.createDirectory(at: macStaging, withIntermediateDirectories: true)
            let slash = count.dir ? "/" : ""
            defer {
                halve = false
                legBase = 0
            }
            halve = true
            legBase = 0
            if let stop = await rsync(from, from.spec(source.path + slash), between, landing: .mac(between), dir: count.dir) { return stop }
            if let halt = halted() { return halt }
            legBase = count.bytes / 2
            return await rsync(to, between + slash, to.spec(staged.path), landing: staged, dir: count.dir)
        case .macRename, .boxRename:
            return .failed("Not a copy.")
        }
    }

    private func direct(_ index: Int, from a: String, _ source: String, to b: String, _ staged: FilePlace, dir: Bool) async -> Bool {
        guard let sending = boxes[a], let receiving = boxes[b], sending.ssh?.overPipe == true, receiving.ssh?.overPipe == true,
              let sender = sending.files as? HostConnection, let receiver = receiving.files as? HostConnection,
              let aDevice = NodeDirectory.shared.entry(forKey: a)?.device, let bDevice = NodeDirectory.shared.entry(forKey: b)?.device
        else { return false }
        let slot = PipeSlots.between(a, b)
        let reading = note
        let waiter = Task { @MainActor [weak self] in
            await PipeSlots.shared.take(slot) { self?.noted(PipeSlots.waitingLine($0)) }
        }
        spawn.whenStopped { waiter.cancel() }
        guard await waiter.value else { return false }
        noted(reading)
        defer { PipeSlots.shared.give(slot) }
        let ticket = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let folder = (staged.path as NSString).deletingLastPathComponent
        if case .failure(let why) = await receiver.pipeExpect(ticket: ticket, from: aDevice, path: folder) {
            log("carry-direct", level: .info, ["item": String(index), "result": "staged", "why": why.message])
            return false
        }
        let sent = await metering(landing: staged) {
            await sender.pipeSend(ticket: ticket, to: bDevice, from: source, into: staged.path, options: dir ? ["--delete"] : [])
        }
        let landed = Self.landedDirect(sent)
        log("carry-direct", level: landed ? .debug : .info, ["item": String(index), "result": landed ? "direct" : "staged", "why": "\(sent)"])
        return landed
    }

    package static func landedDirect(_ sent: Result<Int, HostRefusal>) -> Bool {
        if case .success(0) = sent { true } else { false }
    }

    private func rsync(_ ssh: SyncBox, _ from: String, _ to: String, landing: FilePlace, dir: Bool) async -> Stop? {
        let here = landing.alias == nil
        // Over SSH the box's rsync isn't confined to a served folder, so never send --delete; the box prunes itself.
        let boxPrunes = dir && !here && !ssh.overPipe
        let command = ["/usr/bin/rsync", "-a", "--partial", "--timeout=\(rsyncTimeout)", "--progress"] + (dir && !boxPrunes ? ["--delete"] : [])
            + (here ? BoxLanding.rsyncSafety : []) + ssh.rsyncOptions(false) + [from, to]
        let meter = meter
        let parser = RsyncReader()
        let spawn = spawn
        let slot = ssh.overPipe ? ssh.alias : nil
        if let slot {
            let reading = note
            let waiter = Task { @MainActor [weak self] in
                await PipeSlots.shared.take(slot) { self?.noted(PipeSlots.waitingLine($0)) }
            }
            spawn.whenStopped { waiter.cancel() }
            guard await waiter.value else { return halted() ?? .interrupted("Paused") }
            noted(reading)
        }
        defer { if let slot { PipeSlots.shared.give(slot) } }
        let why = await metering(landing: landing) { await spawn.run([command], output: { meter.set(parser.feed($0)) }) }
        log("carry-rsync", level: spawn.lastStatus == 0 ? .debug : .warn, ["code": String(spawn.lastStatus), "to": landing.alias ?? "mac"])
        if why == nil, boxPrunes, let alias = landing.alias, let stop = await prune(alias, landing.path, like: from) { return stop }
        if why == nil, here {
            let path = landing.path
            let removed = await Task.detached(priority: .userInitiated) { BoxLanding.secure(path) }.value
            if !removed.isEmpty { log("carry-landed-unsafe", level: .warn, ["removed": String(removed.count)]) }
        }
        return why.map { said in
            guard said != "Cancelled" else { return .interrupted(said) }
            HostLog.note(ssh.alias, "carry stopped", "exit \(spawn.lastStatus): " + said)
            return .interrupted(ssh.stopped(status: spawn.lastStatus, said: said))
        }
    }

    private func prune(_ alias: String, _ landing: String, like from: String) async -> Stop? {
        guard let box = boxes[alias] else { return .interrupted("\(NodeNames.name(alias)) can't be reached.") }
        guard box.files.fsOps2 else { return .failed(BoxRequests.unanswered(box.files)) }
        let source = from.hasSuffix("/") ? String(from.dropLast()) : from
        guard let want = await listing(.mac(source)), let have = await box.listing(landing) else {
            return .interrupted("\(NodeNames.name(alias)) couldn't list the copy")
        }
        let extra = have.subtracting(want)
        guard !extra.isEmpty else { return nil }
        if case .failure(let why) = await box.files.syncApply(root: landing, deletes: extra.sorted(), mkdirs: []) { return .interrupted(why.message) }
        return nil
    }

    private func logDifference(_ source: FilePlace, _ copy: FilePlace) async {
        guard let want = await listing(source), let have = await listing(copy) else { return }
        log("carry-missing", level: .warn, ["files": String(want.subtracting(have).count), "dropped": String(have.subtracting(want).count)])
    }

    private func listing(_ place: FilePlace) async -> Set<String>? {
        switch place {
        case .mac(let root):
            return await Task.detached(priority: .utility) { () -> Set<String>? in
                guard let walk = FileManager.default.enumerator(atPath: root) else { return nil }
                var found = Set<String>()
                while let path = walk.nextObject() as? String {
                    var info = stat()
                    guard lstat(root + "/" + path, &info) == 0 else { continue }
                    let kind = info.st_mode & S_IFMT
                    if kind == S_IFREG || kind == S_IFLNK { found.insert(path) }
                }
                return found
            }.value
        case .box(let alias, let root):
            return await boxes[alias]?.listing(root)
        }
    }

    package func landedBytes(_ place: FilePlace) async -> Int64? {
        switch place {
        case .mac(let path):
            return await Task.detached(priority: .utility) { CarryCount.mac(path)?.bytes }.value
        case .box(let alias, let path):
            guard let box = boxes[alias] else { return nil }
            return try? await box.files.count(path).get().bytes
        }
    }

    private func metering<T>(landing: FilePlace? = nil, _ work: @escaping @MainActor () async -> T) async -> T {
        meter.reset()
        let poll = landing.map { place in
            LandedPoll.start(every: pollEvery, into: meter) { [weak self] in
                guard let self else { return nil }
                self.polls += 1
                if let measure = self.measure { return await measure(place) }
                return await self.landedBytes(place)
            }
        }
        defer { poll?.cancel() }
        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                try? await Task.sleep(for: self.tick)
                guard !Task.isCancelled else { return }
                let current = self.halve ? self.meter.value / 2 : self.meter.value
                let now = max(self.floor, min(self.doneBytes + self.legBase + current, self.totalBytes))
                if now != self.bytes {
                    if now > self.bytes { self.note = nil }
                    self.bytes = now
                    self.journal.bytes = now
                    self.checkpoint()
                    self.onProgress?()
                    for box in self.boxes.values { (box.files as? HostConnection)?.bulkMoved() }
                }
            }
        }
        defer { ticker.cancel() }
        return await work()
    }

    private func exists(_ place: FilePlace) async -> Bool {
        switch place {
        case .mac(let path): return FileManager.default.fileExists(atPath: path) || (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
        case .box: return (try? await count(place).get()) != nil
        }
    }

    private func trash(_ place: FilePlace) async -> Result<Void, CarryWhy> {
        switch place {
        case .mac(let path):
            let macTrash = macTrash
            let why = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    try macTrash(path)
                    return nil
                } catch { return error.localizedDescription }
            }.value
            return why.map { .failure(CarryWhy($0)) } ?? .success(())
        case .box(let alias, let path):
            guard let box = boxes[alias] else { return .failure("\(NodeNames.name(alias)) can't be reached.") }
            return await box.files.trash(path).mapError { CarryWhy($0.message) }
        }
    }

    private func remove(_ place: FilePlace) async {
        guard place.name.contains(".kore-") else { return }
        switch place {
        case .mac(let path):
            await Task.detached { try? FileManager.default.removeItem(atPath: path) }.value
        case .box(let alias, let path):
            guard let box = boxes[alias], (try? await count(place).get()) != nil else { return }
            await box.removeLanding(path)
        }
    }

    nonisolated package static func isStaging(_ name: String) -> Bool { LinkFsOps.isLanding(name) }

    private static func hidden(_ name: String) -> String { "." + name + ".kore-" + CarryJournal.token() }
}

package final class CarryMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0
    private var landed: Int64 = 0
    package init() {}
    package var value: Int64 { lock.withLock { max(bytes, landed) } }
    package func set(_ value: Int64) { lock.withLock { bytes = value } }
    package func add(_ count: Int64) { lock.withLock { bytes += count } }
    package func land(_ value: Int64) { lock.withLock { landed = max(landed, value) } }
    package func reset() {
        lock.withLock {
            bytes = 0
            landed = 0
        }
    }
}

package enum LandedPoll {
    @MainActor
    package static func start(every: Duration, into meter: CarryMeter, measure: @escaping @MainActor () async -> Int64?) -> Task<Void, Never> {
        Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: every)
                guard !Task.isCancelled else { return }
                if let bytes = await measure(), !Task.isCancelled { meter.land(bytes) }
            }
        }
    }
}

package struct RsyncProgress: Sendable {
    private var pending: [UInt8] = []
    private var completed: Int64 = 0
    private var current: Int64 = 0

    package init() {}

    package var bytes: Int64 { completed + current }

    package mutating func feed(_ data: Data) {
        for byte in data {
            if byte == 0x0D || byte == 0x0A {
                parse(pending)
                pending.removeAll(keepingCapacity: true)
            } else if pending.count < 4096 {
                pending.append(byte)
            }
        }
    }

    private mutating func parse(_ line: [UInt8]) {
        let text = String(decoding: line, as: UTF8.self)
        let words = text.split(separator: " ", omittingEmptySubsequences: true)
        guard words.count >= 2, words[1].hasSuffix("%"), let count = Int64(words[0].replacingOccurrences(of: ",", with: "")) else { return }
        if text.contains("xfer#") || text.contains("xfr#") {
            completed += count
            current = 0
        } else {
            current = count
        }
    }
}

final class RsyncReader: @unchecked Sendable {
    private let lock = NSLock()
    private var progress = RsyncProgress()
    func feed(_ data: Data) -> Int64 {
        lock.withLock {
            progress.feed(data)
            return progress.bytes
        }
    }
}

package final class Spawn: @unchecked Sendable {
    static func readSome(_ handle: FileHandle, _ most: Int) -> Data? {
        var buffer = [UInt8](repeating: 0, count: most)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(handle.fileDescriptor, $0.baseAddress, most) }
            if count > 0 { return Data(buffer[0..<count]) }
            if count < 0, errno == EINTR { continue }
            return nil
        }
    }

    private let lock = NSLock()
    private var live: [Process] = []
    private var stopped = false
    private var status: Int32 = 0
    private var errorLines = ""

    package init() {}

    var lastStatus: Int32 { lock.withLock { status } }
    var lastErrors: String { lock.withLock { errorLines } }

    package var isStopped: Bool { lock.withLock { stopped } }
    private var stopHooks: [@Sendable () -> Void] = []

    func whenStopped(_ action: @escaping @Sendable () -> Void) {
        let now = lock.withLock { () -> Bool in
            if stopped { return true }
            stopHooks.append(action)
            return false
        }
        if now { action() }
    }

    package func stop() {
        let (running, hooks): ([Process], [@Sendable () -> Void]) = lock.withLock {
            stopped = true
            defer { stopHooks = [] }
            return (live, stopHooks)
        }
        for hook in hooks { hook() }
        for process in running where process.isRunning { process.terminate() }
    }

    package func run(
        _ stages: [[String]], output: (@Sendable (Data) -> Void)? = nil, passed: (@Sendable (Int) -> Void)? = nil
    ) async -> String? {
        guard !stages.isEmpty, stages.allSatisfy({ !$0.isEmpty }) else { return "Nothing to run." }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kore-carry-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        var processes: [Process] = []
        var errors: [URL] = []
        var pipes: [Pipe] = []
        var ends: [AsyncStream<Int32>] = []
        let pump: (from: Pipe, to: Pipe)? = passed != nil && stages.count == 2 ? (Pipe(), Pipe()) : nil
        let read: Pipe? = output.map { _ in Pipe() }
        for (index, stage) in stages.enumerated() {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: stage[0])
            process.arguments = Array(stage.dropFirst())
            let error = scratch.appendingPathComponent("err\(index)")
            FileManager.default.createFile(atPath: error.path, contents: nil)
            errors.append(error)
            process.standardError = try? FileHandle(forWritingTo: error)
            if let pump {
                process.standardInput = index == 0 ? FileHandle.nullDevice : pump.to
            } else {
                process.standardInput = index == 0 ? FileHandle.nullDevice : pipes[index - 1]
            }
            if index < stages.count - 1 {
                if let pump {
                    process.standardOutput = pump.from
                } else {
                    let pipe = Pipe()
                    pipes.append(pipe)
                    process.standardOutput = pipe
                }
            } else {
                process.standardOutput = read ?? FileHandle.nullDevice
            }
            let (end, ended) = AsyncStream<Int32>.makeStream()
            process.terminationHandler = { ended.yield($0.terminationStatus); ended.finish() }
            ends.append(end)
            processes.append(process)
        }
        var started: [Bool] = []
        let go: Bool = lock.withLock {
            guard !stopped else { return false }
            live = processes
            return true
        }
        if go {
            for process in processes {
                do {
                    try process.run()
                    started.append(true)
                } catch {
                    started.append(false)
                }
            }
        }
        for pipe in pipes {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        var readers: [AsyncStream<Void>] = []
        if let pump, let passed {
            try? pump.from.fileHandleForWriting.close()
            try? pump.to.fileHandleForReading.close()
            let (source, sink) = (pump.from.fileHandleForReading, pump.to.fileHandleForWriting)
            // Without F_SETNOSIGPIPE a write after the reader closes raises SIGPIPE and kills Kore.
            _ = fcntl(sink.fileDescriptor, F_SETNOSIGPIPE, 1)
            readers.append(Self.background {
                while let piece = Self.readSome(source, 256 * 1024) {
                    guard (try? sink.write(contentsOf: piece)) != nil else { break }
                    passed(piece.count)
                }
                try? sink.close()
                try? source.close()
            })
        }
        if let read, let output {
            try? read.fileHandleForWriting.close()
            let source = read.fileHandleForReading
            readers.append(Self.background {
                while let piece = Self.readSome(source, 64 * 1024) { output(piece) }
                try? source.close()
            })
        }
        if started.contains(false) { stop() }
        var failed = !go || started.contains(false)
        var exit: Int32 = failed ? -1 : 0
        for (index, end) in ends.enumerated() where index < started.count && started[index] {
            for await status in end where status != 0 {
                failed = true
                if exit == 0 { exit = status }
            }
        }
        for reader in readers {
            for await _ in reader {}
        }
        for process in processes { try? (process.standardError as? FileHandle)?.close() }
        let tail = errors.flatMap { url -> [Substring] in
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            return text.split(whereSeparator: \.isNewline).suffix(3)
        }.suffix(3).joined(separator: " | ")
        lock.withLock {
            live = []
            status = exit
            errorLines = String(tail.prefix(600))
        }
        guard failed else { return nil }
        if lock.withLock({ stopped }) { return "Cancelled" }
        let said = errors.reversed().compactMap { url -> String? in
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            return text.split(whereSeparator: \.isNewline).last.map(String.init)
        }.first
        return said ?? "The copy stopped."
    }

    private static func background(_ work: @escaping @Sendable () -> Void) -> AsyncStream<Void> {
        let (stream, done) = AsyncStream<Void>.makeStream()
        Thread.detachNewThread {
            work()
            done.finish()
        }
        return stream
    }
}
