import Foundation
import LinkProtocol
import KoreCore

package struct BoxListing: Sendable, Equatable {
    package var path: String
    package var entries: [FileEntry]
    package var more: Bool

    package init(path: String, entries: [FileEntry], more: Bool) {
        self.path = path
        self.entries = entries
        self.more = more
    }
}

package struct BoxFileRead: Sendable, Equatable {
    package var path: String
    package var kind: FileReadKind
    package var size: Int64
    package var text: String?
    package var image: Data?
    package var truncated: Bool
    package var stamp: FileStamp?
    package var unchanged = false

    package init(path: String, kind: FileReadKind, size: Int64, text: String?, image: Data?, truncated: Bool, stamp: FileStamp? = nil) {
        self.stamp = stamp
        self.path = path
        self.kind = kind
        self.size = size
        self.text = text
        self.image = image
        self.truncated = truncated
    }
}

@MainActor
package protocol BoxFileSource: AnyObject {
    var alias: String { get }
    func list(_ path: String?, hidden: Bool) async -> Result<BoxListing, HostRefusal>
    func read(_ path: String, max: Int?, base: FileStamp?) async -> Result<BoxFileRead, HostRefusal>
    func makeFolder(_ path: String) async -> Result<String, HostRefusal>
    func write(_ path: String, _ bytes: Data, base: FileStamp?) async -> Result<FileStamp, BoxWriteFailure>
    func create(_ path: String, folder: Bool) async -> Result<String, HostRefusal>
    func rename(_ from: String, to: String) async -> Result<String, HostRefusal>
    func trash(_ path: String) async -> Result<Void, HostRefusal>
    func search(_ root: String, _ query: String, text: Bool, max: Int, pages: (@MainActor ([FileHit]) -> Void)?)
        async -> Result<(hits: [FileHit], more: Bool), HostRefusal>
    func watch(_ key: String, _ folders: Set<String>, changed: (@MainActor (BoxChange) -> Void)?) async -> Bool
    func copy(_ from: String, to: String, run: BoxCopyRun?, resume: Bool) async -> Result<String, HostRefusal>
    func count(_ path: String) async -> Result<CarryCount, HostRefusal>
    var fsOps2: Bool { get }
    func syncApply(root: String, deletes: [String], mkdirs: [String]) async -> Result<BoxApplied, HostRefusal>
    func stat(_ path: String) async -> Result<BoxStat?, HostRefusal>
    func find(_ path: String) async -> Result<Set<String>?, HostRefusal>
    func trashLanding(_ path: String) async -> Result<Void, HostRefusal>
    func bytes(_ path: String, offset: Int64, base: FileStamp?) async -> Result<BoxBytes, HostRefusal>
    func usage(_ path: String, run: BoxUsageRun) async -> Result<FolderUsage, HostRefusal>
    func lastWork(_ path: String) async -> LastWorkSeen?
}

package struct BoxBytes: Sendable, Equatable {
    package var data: Data
    package var size: Int64
    package var stamp: FileStamp?
    package var unchanged = false

    package init(data: Data, size: Int64, stamp: FileStamp?, unchanged: Bool = false) {
        self.data = data
        self.size = size
        self.stamp = stamp
        self.unchanged = unchanged
    }
}

package enum BoxFetchFailure: Error, Equatable, Sendable {
    case tooLarge(Int64)
    case refused(String)
}

package struct BoxApplied: Sendable, Equatable {
    package var deleted = 0
    package var made = 0
    package var skipped = 0
    package init(deleted: Int = 0, made: Int = 0, skipped: Int = 0) {
        self.deleted = deleted
        self.made = made
        self.skipped = skipped
    }
}

package struct BoxStat: Sendable, Equatable {
    package var files: Int
    package var bytes: Int64
    package var free: Int64
    package init(files: Int, bytes: Int64, free: Int64) {
        self.files = files
        self.bytes = bytes
        self.free = free
    }
}

package struct BoxChange: Sendable, Equatable {
    package var folders: Set<String>
    package var names: [String: [String]]
    package init(folders: Set<String>, names: [String: [String]] = [:]) {
        self.folders = folders
        self.names = names
    }

    package var paths: Set<String> { Set(names.flatMap { folder, names in names.map { folder + "/" + $0 } }) }
}

extension BoxFileSource {
    package func read(_ path: String, max: Int?) async -> Result<BoxFileRead, HostRefusal> { await read(path, max: max, base: nil) }

    package func copy(_ from: String, to: String, run: BoxCopyRun?, resume: Bool) async -> Result<String, HostRefusal> {
        .failure(HostRefusal(message: "\(NodeNames.name(alias)) needs an update to copy files"))
    }

    package func count(_ path: String) async -> Result<CarryCount, HostRefusal> {
        .failure(HostRefusal(message: "\(NodeNames.name(alias)) needs an update to copy files"))
    }

    package func lastWork(_ path: String) async -> LastWorkSeen? { nil }

    package func usage(_ path: String, run: BoxUsageRun) async -> Result<FolderUsage, HostRefusal> {
        .failure(HostRefusal(message: "\(NodeNames.name(alias)) needs an update to count folders"))
    }

    package var fsOps2: Bool { false }
    package func syncApply(root: String, deletes: [String], mkdirs: [String]) async -> Result<BoxApplied, HostRefusal> { .failure(Self.olderBox(alias)) }
    package func stat(_ path: String) async -> Result<BoxStat?, HostRefusal> { .failure(Self.olderBox(alias)) }
    package func find(_ path: String) async -> Result<Set<String>?, HostRefusal> { .failure(Self.olderBox(alias)) }
    package func trashLanding(_ path: String) async -> Result<Void, HostRefusal> { .failure(Self.olderBox(alias)) }

    static func olderBox(_ alias: String) -> HostRefusal { HostRefusal(message: "\(NodeNames.name(alias)) needs an update for that") }

    package func bytes(_ path: String, offset: Int64, base: FileStamp?) async -> Result<BoxBytes, HostRefusal> {
        .failure(HostRefusal(message: "\(NodeNames.name(alias)) needs an update to preview this"))
    }

    package func fetch(_ path: String, to file: URL, cap: Int64, base: FileStamp?) async
        -> Result<(stamp: FileStamp?, written: Bool), BoxFetchFailure>
    {
        let files = FileManager.default
        let part = file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent + ".part")
        defer { try? files.removeItem(at: part) }
        for _ in 0..<2 {
            guard files.createFile(atPath: part.path, contents: nil), let out = FileHandle(forWritingAtPath: part.path) else {
                return .failure(.refused("Kore can't keep a copy of it on this Mac."))
            }
            var offset: Int64 = 0
            var stamp: FileStamp?
            var changed = false
            pieces: while true {
                if Task.isCancelled {
                    try? out.close()
                    return .failure(.refused("Stopped."))
                }
                switch await bytes(path, offset: offset, base: offset == 0 ? base : nil) {
                case .failure(let why):
                    try? out.close()
                    return .failure(.refused(why.message))
                case .success(let piece):
                    if piece.unchanged {
                        try? out.close()
                        return .success((base, false))
                    }
                    if piece.size > cap {
                        try? out.close()
                        return .failure(.tooLarge(piece.size))
                    }
                    if offset == 0 {
                        stamp = piece.stamp
                    } else if piece.stamp != stamp {
                        changed = true
                        break pieces
                    }
                    guard offset + Int64(piece.data.count) <= piece.size, !piece.data.isEmpty || offset == piece.size else {
                        try? out.close()
                        return .failure(.refused("\(NodeNames.name(alias)) sent the file short."))
                    }
                    do { try out.write(contentsOf: piece.data) } catch {
                        try? out.close()
                        return .failure(.refused("Kore can't keep a copy of it on this Mac."))
                    }
                    offset += Int64(piece.data.count)
                    if offset >= piece.size { break pieces }
                }
            }
            try? out.close()
            if changed { continue }
            do {
                if files.fileExists(atPath: file.path) {
                    _ = try files.replaceItemAt(file, withItemAt: part)
                } else {
                    try files.moveItem(at: part, to: file)
                }
            } catch {
                return .failure(.refused("Kore can't keep a copy of it on this Mac."))
            }
            return .success((stamp, true))
        }
        return .failure(.refused("It kept changing on \(NodeNames.name(alias)) as it came."))
    }
}

@MainActor
package final class BoxCopyRun {
    package var progress: ((Int64, Int64) -> Void)?
    package private(set) var cancelled = false
    private var stop: (() -> Void)?

    package init(progress: ((Int64, Int64) -> Void)? = nil) { self.progress = progress }

    func started(_ id: String, stop: @escaping () -> Void) {
        self.stop = stop
        if cancelled { stop() }
    }

    package func cancel() {
        guard !cancelled else { return }
        cancelled = true
        stop?()
    }
}

@MainActor
package final class BoxUsageRun {
    package var progress: ((FolderUsage) -> Void)?
    package private(set) var cancelled = false
    private var stop: (() -> Void)?

    package init(progress: ((FolderUsage) -> Void)? = nil) { self.progress = progress }

    func started(_ id: String, stop: @escaping () -> Void) {
        self.stop = stop
        if cancelled { stop() }
    }

    package func cancel() {
        guard !cancelled else { return }
        cancelled = true
        stop?()
    }
}

package enum BoxWriteFailure: Error, Equatable, Sendable {
    case conflict(FileStamp?)
    case refused(String)
}

extension HostConnection: BoxFileSource {
    static let previewMax = 960 * 1024

    package func list(_ path: String?, hidden: Bool) async -> Result<BoxListing, HostRefusal> {
        let result = await files(.fsList, ControlArgs(path: path, hidden: hidden ? true : nil))
        guard result.ok, let entries = result.entries else { return .failure(refusal(result)) }
        return .success(BoxListing(path: result.path ?? path ?? "", entries: entries, more: result.more == true))
    }

    package func read(_ path: String, max: Int?, base: FileStamp?) async -> Result<BoxFileRead, HostRefusal> {
        let result = await files(.fsRead, ControlArgs(path: path, max: max ?? Self.previewMax, base: base))
        if result.ok, result.unchanged == true, let base {
            var same = BoxFileRead(path: path, kind: .text, size: base.size, text: nil, image: nil, truncated: false, stamp: base)
            same.unchanged = true
            return .success(same)
        }
        guard result.ok, let kind = result.kind else { return .failure(refusal(result)) }
        return .success(BoxFileRead(
            path: result.path ?? path, kind: kind, size: result.size ?? 0, text: result.text,
            image: result.data.flatMap { Data(base64Encoded: $0) }, truncated: result.truncated == true,
            stamp: result.mtime.map { FileStamp(size: result.size ?? 0, mtime: $0) }))
    }

    package func bytes(_ path: String, offset: Int64, base: FileStamp?) async -> Result<BoxBytes, HostRefusal> {
        guard caps.contains(LinkFiles.bytesCap) else { return .failure(HostRefusal(message: "\(NodeNames.name(alias)) needs an update to preview this")) }
        var args = ControlArgs(path: path, base: base)
        args.offset = offset
        let result = await files(.fsRead, args)
        if result.ok, result.unchanged == true, let base { return .success(BoxBytes(data: Data(), size: base.size, stamp: base, unchanged: true)) }
        guard result.ok, let size = result.size, let data = result.data.flatMap({ Data(base64Encoded: $0) }) else { return .failure(refusal(result)) }
        return .success(BoxBytes(data: data, size: size, stamp: result.mtime.map { FileStamp(size: size, mtime: $0) }))
    }

    package func write(_ path: String, _ bytes: Data, base: FileStamp?) async -> Result<FileStamp, BoxWriteFailure> {
        var args = ControlArgs(path: path, base: base)
        if bytes.count <= LinkFiles.inlineMax, let text = String(data: bytes, encoding: .utf8) {
            args.text = text
        } else {
            guard bytes.count <= LinkUploads.maxSize else { return .failure(.refused("Files can be at most 12 MB.")) }
            switch await upload(bytes, name: (path as NSString).lastPathComponent, mime: "application/octet-stream") {
            case .success(let blob): args.blob = blob
            case .failure(let why): return .failure(.refused(why.message))
            }
        }
        let result = await files(.fsWrite, args)
        if result.code == .conflict { return .failure(.conflict(result.mtime.map { FileStamp(size: result.size ?? 0, mtime: $0) })) }
        guard result.ok else { return .failure(.refused(refusal(result).message)) }
        return .success(FileStamp(size: result.size ?? Int64(bytes.count), mtime: result.mtime ?? 0))
    }

    package func create(_ path: String, folder: Bool) async -> Result<String, HostRefusal> {
        let result = await files(.fsCreate, ControlArgs(path: path, dir: folder ? true : nil))
        return result.ok ? .success(result.path ?? path) : .failure(refusal(result))
    }

    package func rename(_ from: String, to: String) async -> Result<String, HostRefusal> {
        let result = await files(.fsRename, ControlArgs(from: from, to: to))
        return result.ok ? .success(result.path ?? to) : .failure(refusal(result))
    }

    package func trash(_ path: String) async -> Result<Void, HostRefusal> {
        let result = await files(.fsDelete, ControlArgs(path: path))
        return result.ok ? .success(()) : .failure(refusal(result))
    }

    package func copy(_ from: String, to: String, run: BoxCopyRun?, resume: Bool) async -> Result<String, HostRefusal> {
        let result = await files(.fsCopy, ControlArgs(from: from, to: to, resume: resume ? true : nil), copy: run)
        return result.ok ? .success(result.path ?? to) : .failure(refusal(result, copying: true))
    }

    package func usage(_ path: String, run: BoxUsageRun) async -> Result<FolderUsage, HostRefusal> {
        let result = await files(.fsUsage, ControlArgs(path: path), usage: run)
        guard result.ok, let usage = result.usage else { return .failure(usageRefusal(result)) }
        return .success(usage)
    }

    package func lastWork(_ path: String) async -> LastWorkSeen? {
        let result = await files(.fsWork, ControlArgs(path: path))
        return result.ok ? result.work : nil
    }

    private func usageRefusal(_ result: FilesResult) -> HostRefusal {
        if result.ok || (result.code == .invalid && [LinkPolicy.unknownCommand, LinkPolicy.unknownBefore, LinkPolicy.notTaken, LinkPolicy.notTakenBefore].contains(result.message)) {
            return HostRefusal(message: "\(NodeNames.name(alias)) needs an update to count folders")
        }
        return refusal(result)
    }

    package func count(_ path: String) async -> Result<CarryCount, HostRefusal> {
        let result = await files(.fsCount, ControlArgs(path: path))
        guard result.ok, let files = result.files else { return .failure(refusal(result, copying: true)) }
        return .success(CarryCount(files: files, bytes: result.size ?? 0, dir: result.dir == true))
    }

    package func search(_ root: String, _ query: String, text: Bool, max: Int, pages: (@MainActor ([FileHit]) -> Void)?)
        async -> Result<(hits: [FileHit], more: Bool), HostRefusal>
    {
        let result = await files(.fsSearch, ControlArgs(mode: text ? "text" : "name", max: max, root: root, query: query), pages: pages)
        guard result.ok else { return .failure(refusal(result)) }
        return .success((result.hits ?? [], result.more == true))
    }

    package func watch(_ key: String, _ folders: Set<String>, changed: (@MainActor (BoxChange) -> Void)?) async -> Bool {
        if folders.isEmpty { fileWatchers[key] = nil } else { fileWatchers[key] = (folders, changed) }
        return await sendWatches()
    }

    @discardableResult
    func sendWatches() async -> Bool {
        let all = fileWatchers.values.reduce(into: Set<String>()) { $0.formUnion($1.folders) }
        guard isOnline else { return false }
        let result = await files(.fsWatch, ControlArgs(folders: Array(all.sorted().prefix(LinkFiles.watchMax))))
        return result.ok && result.watching != false && all.count <= LinkFiles.watchMax
    }

    func filesChanged(_ raw: Data) {
        guard let changed = try? JSONDecoder().decode(FilesChanged.self, from: raw) else { return }
        let folders = Set(changed.folders)
        for watcher in fileWatchers.values {
            let mine = folders.intersection(watcher.folders)
            if !mine.isEmpty { watcher.changed?(BoxChange(folders: mine, names: (changed.names ?? [:]).filter { mine.contains($0.key) })) }
        }
    }

    func filesProgress(_ raw: Data) {
        guard let said = try? JSONDecoder().decode(FilesProgress.self, from: raw) else { return }
        fileCopies[said.id]?.progress?(said.bytes, said.total)
    }

    func filesUsage(_ raw: Data) {
        guard let said = try? JSONDecoder().decode(FilesUsage.self, from: raw) else { return }
        fileUsages[said.id]?.progress?(said.usage)
    }

    func filesHits(_ raw: Data) {
        guard let page = try? JSONDecoder().decode(FilesHits.self, from: raw) else { return }
        fileHits[page.id]?(page.hits)
    }

    package var fsOps2: Bool { isOnline && caps.contains(LinkFsOps.cap) }

    package func syncApply(root: String, deletes: [String], mkdirs: [String]) async -> Result<BoxApplied, HostRefusal> {
        var total = BoxApplied()
        for turn in Self.turns(deletes.map { (true, $0) } + mkdirs.map { (false, $0) }) {
            let args = ControlArgs(
                root: root, deletes: turn.filter(\.0).map(\.1).nilIfEmpty, mkdirs: turn.filter { !$0.0 }.map(\.1).nilIfEmpty)
            let result = await files(.syncApply, args)
            guard result.ok else { return .failure(refusal(result)) }
            total.deleted += result.deleted ?? 0
            total.made += result.made ?? 0
            total.skipped += result.skipped ?? 0
        }
        return .success(total)
    }

    nonisolated static func turns<T>(_ paths: [(T, String)]) -> [[(T, String)]] {
        var turns: [[(T, String)]] = []
        var turn: [(T, String)] = []
        var bytes = 0
        for path in paths {
            let size = path.1.utf8.reduce(4) { $0 + ($1 == 0x22 || $1 == 0x5c ? 2 : 1) }
            if !turn.isEmpty, turn.count >= LinkFsOps.applyMax || bytes + size > LinkFsOps.applyBytes {
                turns.append(turn)
                turn = []
                bytes = 0
            }
            turn.append(path)
            bytes += size
        }
        if !turn.isEmpty { turns.append(turn) }
        return turns
    }

    package func stat(_ path: String) async -> Result<BoxStat?, HostRefusal> {
        let result = await files(.fsStat, ControlArgs(path: path))
        if result.code == .goneFile { return .success(nil) }
        guard result.ok, let count = result.files else { return .failure(refusal(result)) }
        return .success(BoxStat(files: count, bytes: result.size ?? 0, free: result.free ?? 0))
    }

    package func pipeOpen(_ argv: [String]) async -> Result<Data, HostRefusal> {
        var args = ControlArgs()
        args.argv = argv
        let result = await files(.pipeOpen, args)
        guard result.ok, let ticket = result.ticket.flatMap({ Data(base64Encoded: $0) }) else { return .failure(refusal(result)) }
        return .success(ticket)
    }

    package func find(_ path: String) async -> Result<Set<String>?, HostRefusal> {
        let result = await files(.fsFind, ControlArgs(path: path))
        guard result.ok, let paths = result.paths else { return .failure(refusal(result)) }
        return .success(result.more == true ? nil : Set(paths))
    }

    package func pipeExpect(ticket: Data, from device: UUID, path: String) async -> Result<Void, HostRefusal> {
        var args = ControlArgs(path: path)
        args.ticket = ticket.base64EncodedString()
        args.device = device.uuidString
        let result = await files(.pipeExpect, args)
        return result.ok ? .success(()) : .failure(refusal(result))
    }

    package func pipeSend(ticket: Data, to device: UUID, from: String, into: String, options: [String]) async -> Result<Int, HostRefusal> {
        var args = ControlArgs(from: from, to: into)
        args.ticket = ticket.base64EncodedString()
        args.device = device.uuidString
        args.argv = options
        let result = await files(.pipeSend, args)
        if let status = result.status { return .success(status) }
        return .failure(refusal(result))
    }

    package func trashLanding(_ path: String) async -> Result<Void, HostRefusal> {
        let result = await files(.fsDelete, ControlArgs(path: path, landing: true))
        return result.ok ? .success(()) : .failure(refusal(result))
    }

    package func makeFolder(_ path: String) async -> Result<String, HostRefusal> {
        let result = await files(.fsMkdir, ControlArgs(path: path))
        guard result.ok else { return .failure(refusal(result)) }
        return .success(result.path ?? path)
    }

    private func files(
        _ kind: ControlKind, _ args: ControlArgs, pages: (@MainActor ([FileHit]) -> Void)? = nil, copy: BoxCopyRun? = nil,
        usage: BoxUsageRun? = nil
    ) async -> FilesResult {
        switch phase {
        case .refused(let why): return .refused("", .unknown, why.line(alias))
        case .offline, .idle: return .refused("", .unknown, "\(NodeNames.name(alias)) can't be reached")
        case .connecting, .online: break
        }
        var asked = ""
        let (result, raw) = await commandRaw { id in
            asked = id
            if let pages { fileHits[id] = pages }
            if let copy {
                fileCopies[id] = copy
                copy.started(id) { [weak self] in
                    var cancel = ControlArgs()
                    cancel.copyId = id
                    Task { _ = await self?.files(.fsCancel, cancel) }
                }
            }
            if let usage {
                fileUsages[id] = usage
                usage.started(id) { [weak self] in
                    var cancel = ControlArgs()
                    cancel.copyId = id
                    Task { _ = await self?.files(.fsCancel, cancel) }
                }
            }
            return HostWire.command(id: id, .control(kind, args))
        }
        fileHits[asked] = nil
        fileCopies[asked] = nil
        fileUsages[asked] = nil
        if let raw, let decoded = try? JSONDecoder().decode(FilesResult.self, from: raw) { return decoded }
        return FilesResult(id: result.id, ok: result.ok, code: result.code, message: result.message)
    }

    private func refusal(_ result: FilesResult, copying: Bool = false) -> HostRefusal {
        if result.ok { return HostRefusal(message: copying ? "\(NodeNames.name(alias)) needs an update to copy files" : "\(NodeNames.name(alias)) sent nothing") }
        if result.code == .invalid, [LinkPolicy.unknownCommand, LinkPolicy.unknownBefore, LinkPolicy.notTaken, LinkPolicy.notTakenBefore].contains(result.message) {
            return HostRefusal(message: "\(NodeNames.name(alias)) needs an update to \(copying ? "copy" : "show") files")
        }
        if result.code == .deniedControl { return HostRefusal(message: "Files need a grant with full control on \(NodeNames.name(alias))") }
        return HostRefusal(message: result.message ?? "\(NodeNames.name(alias)) refused it")
    }
}

extension Array {
    fileprivate var nilIfEmpty: Self? { isEmpty ? nil : self }
}

package enum BoxRequests {
    @MainActor package static func unanswered(_ files: any BoxFileSource) -> String {
        let name = NodeNames.name(files.alias)
        if let link = files as? HostConnection, !link.isOnline { return "\(name) isn't connected" }
        if let link = files as? HostConnection, link.control != .full, link.boxMinor >= 12 { return grantLine(name) }
        return updateLine(name)
    }

    static func updateLine(_ name: String) -> String { "\(name) needs a kore-host update for this · Update it from its card" }
    package static func grantLine(_ name: String) -> String { "\(name) gives this Mac less than full control · set it up again" }
}
