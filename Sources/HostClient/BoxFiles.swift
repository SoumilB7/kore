import Foundation
import LinkProtocol
import KoreCore

// Link 1.7 on the Mac's side: a box's folders listed and its files read, for a box window's
// explorer and the Welcome's folder browser (`LinkFiles.swift`). Nothing here runs until asked;
// nothing is kept on this Mac.

/// A folder's listing as the box gave it.
package struct BoxListing: Sendable, Equatable {
    /// The folder, as the box normalised it.
    package var path: String
    package var entries: [FileEntry]
    /// The box stopped at its cap: there's more in the folder than these.
    package var more: Bool

    package init(path: String, entries: [FileEntry], more: Bool) {
        self.path = path
        self.entries = entries
        self.more = more
    }
}

/// A file as `fs.read` found it.
package struct BoxFileRead: Sendable, Equatable {
    package var path: String
    package var kind: FileReadKind
    package var size: Int64
    package var text: String?
    package var image: Data?
    package var truncated: Bool
    /// The file as it was read: what a save checks it against (1.8; nil from an older box).
    package var stamp: FileStamp?
    /// Read with the stamp the client holds, and still that: nothing else came.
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

/// What lists and reads a box's files: the link, or a test's stand-in.
@MainActor
package protocol BoxFileSource: AnyObject {
    var alias: String { get }
    func list(_ path: String?, hidden: Bool) async -> Result<BoxListing, HostRefusal>
    /// `base`: the stamp held; the box answers `unchanged` when the file is still that.
    func read(_ path: String, max: Int?, base: FileStamp?) async -> Result<BoxFileRead, HostRefusal>
    func makeFolder(_ path: String) async -> Result<String, HostRefusal>
    // 1.8: a served folder's files edited, found and watched.
    func write(_ path: String, _ bytes: Data, base: FileStamp?) async -> Result<FileStamp, BoxWriteFailure>
    func create(_ path: String, folder: Bool) async -> Result<String, HostRefusal>
    func rename(_ from: String, to: String) async -> Result<String, HostRefusal>
    func trash(_ path: String) async -> Result<Void, HostRefusal>
    /// Text hits come in `pages` as the box finds them; the result holds the rest. A new search
    /// on the box stops the one before.
    func search(_ root: String, _ query: String, text: Bool, max: Int, pages: (@MainActor ([FileHit]) -> Void)?)
        async -> Result<(hits: [FileHit], more: Bool), HostRefusal>
    /// Watches `folders` for `key` (a window), with the other keys' on this box; `changed` gets
    /// the folders that changed. False when the box can't watch them.
    func watch(_ key: String, _ folders: Set<String>, changed: (@MainActor (BoxChange) -> Void)?) async -> Bool
    // 1.11: an entry copied within the served folders, and an entry's files and bytes counted.
    /// `run`: the box's progress as it comes, and its Cancel. `resume`: what a stopped copy to the
    /// same `to` left is kept and finished (`LinkFiles.copyLanding`).
    func copy(_ from: String, to: String, run: BoxCopyRun?, resume: Bool) async -> Result<String, HostRefusal>
    func count(_ path: String) async -> Result<CarryCount, HostRefusal>
    // 1.12 (`LinkFsOps`): what the Mac ran in a shell over SSH, done by the box; only when it
    // says it can (`fsOps2`), else the shell as before.
    var fsOps2: Bool { get }
    /// A sync round's deletes and new folders inside `root`, sent in turns of `LinkFsOps.applyMax`.
    func syncApply(root: String, deletes: [String], mkdirs: [String]) async -> Result<BoxApplied, HostRefusal>
    /// A folder's carried files, their bytes and the room left on its disk; nil when it isn't there.
    func stat(_ path: String) async -> Result<BoxStat?, HostRefusal>
    /// The files and links under a folder, by path inside it; nil past the box's cap.
    func find(_ path: String) async -> Result<Set<String>?, HostRefusal>
    /// A carry's landing (`LinkFsOps.isLanding`) to the box's trash.
    func trashLanding(_ path: String) async -> Result<Void, HostRefusal>
    // 1.15 (`LinkFiles.bytesCap`): a file's own bytes from `offset`, of any kind, a piece at a time.
    /// `base`: the stamp held; the box answers `unchanged` when the file is still that.
    func bytes(_ path: String, offset: Int64, base: FileStamp?) async -> Result<BoxBytes, HostRefusal>
    /// A folder's Info, counted by the box (`fs.usage`): its totals to `run` as they come, its
    /// Cancel there too; the last word, done or "at least".
    func usage(_ path: String, run: BoxUsageRun) async -> Result<FolderUsage, HostRefusal>
    /// A folder's last work on the box (`fs.work`): the box chat that last edited there, its title
    /// now, when. Nil for none, and from a box too old to say.
    func lastWork(_ path: String) async -> LastWorkSeen?
}

/// A piece of a box file's bytes (`fs.read {offset}`): the file's whole size and its stamp.
package struct BoxBytes: Sendable, Equatable {
    package var data: Data
    package var size: Int64
    package var stamp: FileStamp?
    /// Asked with the stamp held, and still that: nothing came.
    package var unchanged = false

    package init(data: Data, size: Int64, stamp: FileStamp?, unchanged: Bool = false) {
        self.data = data
        self.size = size
        self.stamp = stamp
        self.unchanged = unchanged
    }
}

/// Why a box file didn't come whole to this Mac: past the cap (its size), or the box's words.
package enum BoxFetchFailure: Error, Equatable, Sendable {
    case tooLarge(Int64)
    case refused(String)
}

/// What a `sync.apply` did on the box, all its turns together.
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

/// A box folder as `fs.stat` found it.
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

/// What the box said changed: folders, and in each the entries' names when it said them.
package struct BoxChange: Sendable, Equatable {
    package var folders: Set<String>
    package var names: [String: [String]]
    package init(folders: Set<String>, names: [String: [String]] = [:]) {
        self.folders = folders
        self.names = names
    }

    /// The files it names (a folder said without names: none; read those whole).
    package var paths: Set<String> { Set(names.flatMap { folder, names in names.map { folder + "/" + $0 } }) }
}

extension BoxFileSource {
    package func read(_ path: String, max: Int?) async -> Result<BoxFileRead, HostRefusal> { await read(path, max: max, base: nil) }

    /// A stand-in that doesn't copy: as a box from before 1.11 answers.
    package func copy(_ from: String, to: String, run: BoxCopyRun?, resume: Bool) async -> Result<String, HostRefusal> {
        .failure(HostRefusal(message: "\(NodeNames.name(alias)) needs an update to copy files"))
    }

    package func count(_ path: String) async -> Result<CarryCount, HostRefusal> {
        .failure(HostRefusal(message: "\(NodeNames.name(alias)) needs an update to copy files"))
    }

    /// A stand-in that keeps no last work: as a box from before `fs.work` answers.
    package func lastWork(_ path: String) async -> LastWorkSeen? { nil }

    /// A stand-in that doesn't count: as a box from before `fs.usage` answers.
    package func usage(_ path: String, run: BoxUsageRun) async -> Result<FolderUsage, HostRefusal> {
        .failure(HostRefusal(message: "\(NodeNames.name(alias)) needs an update to count folders"))
    }

    /// A stand-in from before 1.12: its callers use the shell.
    package var fsOps2: Bool { false }
    package func syncApply(root: String, deletes: [String], mkdirs: [String]) async -> Result<BoxApplied, HostRefusal> { .failure(Self.olderBox(alias)) }
    package func stat(_ path: String) async -> Result<BoxStat?, HostRefusal> { .failure(Self.olderBox(alias)) }
    package func find(_ path: String) async -> Result<Set<String>?, HostRefusal> { .failure(Self.olderBox(alias)) }
    package func trashLanding(_ path: String) async -> Result<Void, HostRefusal> { .failure(Self.olderBox(alias)) }

    static func olderBox(_ alias: String) -> HostRefusal { HostRefusal(message: "\(NodeNames.name(alias)) needs an update for that") }

    /// A stand-in from before 1.15: no file's bytes.
    package func bytes(_ path: String, offset: Int64, base: FileStamp?) async -> Result<BoxBytes, HostRefusal> {
        .failure(HostRefusal(message: "\(NodeNames.name(alias)) needs an update to preview this"))
    }

    /// The whole file into `file`, in pieces of at most `LinkFiles.pieceMax` written to a part file
    /// beside it and moved over it at the end; nothing is written on the box. A file that changes
    /// on the way is read again from the start (once). Past `cap`: `tooLarge`, nothing kept.
    /// `base`: the stamp of what `file` holds; when the box still has that, nothing comes and
    /// `written` is false.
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

/// A copy on a box under way (`fs.copy`): its bytes as the box says them, and its Cancel
/// (`fs.cancel`), which works once the command has gone.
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

/// A folder Info count on a box under way (`fs.usage`): its totals as the box says them, and
/// its Cancel (`fs.cancel`), which works once the command has gone.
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

/// Why a save didn't go: the file changed on the box since it was read (its stamp now, if it's
/// still there), or the box refused.
package enum BoxWriteFailure: Error, Equatable, Sendable {
    case conflict(FileStamp?)
    case refused(String)
}

extension HostConnection: BoxFileSource {
    package func list(_ path: String?, hidden: Bool) async -> Result<BoxListing, HostRefusal> {
        let result = await files(.fsList, ControlArgs(path: path, hidden: hidden ? true : nil))
        guard result.ok, let entries = result.entries else { return .failure(refusal(result)) }
        return .success(BoxListing(path: result.path ?? path ?? "", entries: entries, more: result.more == true))
    }

    package func read(_ path: String, max: Int?, base: FileStamp?) async -> Result<BoxFileRead, HostRefusal> {
        let result = await files(.fsRead, ControlArgs(path: path, max: max, base: base))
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

    /// Text up to `LinkFiles.inlineMax` goes in the command; more (or bytes that aren't UTF-8)
    /// goes as an upload first (12 MB at most).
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

    /// Every window's open folders on this box, as one `fs.watch` (the box keeps one set a link).
    @discardableResult
    package func sendWatches() async -> Bool {
        let all = fileWatchers.values.reduce(into: Set<String>()) { $0.formUnion($1.folders) }
        guard isOnline else { return false }
        let result = await files(.fsWatch, ControlArgs(folders: Array(all.sorted().prefix(LinkFiles.watchMax))))
        return result.ok && result.watching != false && all.count <= LinkFiles.watchMax
    }

    /// `fs.changed`: to each window whose folders it names.
    func filesChanged(_ raw: Data) {
        guard let changed = try? JSONDecoder().decode(FilesChanged.self, from: raw) else { return }
        let folders = Set(changed.folders)
        for watcher in fileWatchers.values {
            let mine = folders.intersection(watcher.folders)
            if !mine.isEmpty { watcher.changed?(BoxChange(folders: mine, names: (changed.names ?? [:]).filter { mine.contains($0.key) })) }
        }
    }

    /// `fs.progress`: how far a running copy is, to its asker.
    func filesProgress(_ raw: Data) {
        guard let said = try? JSONDecoder().decode(FilesProgress.self, from: raw) else { return }
        fileCopies[said.id]?.progress?(said.bytes, said.total)
    }

    /// `fs.usage`: a running folder Info count's totals, to its asker.
    func filesUsage(_ raw: Data) {
        guard let said = try? JSONDecoder().decode(FilesUsage.self, from: raw) else { return }
        fileUsages[said.id]?.progress?(said.usage)
    }

    /// `fs.hits`: a page of a running search, to its asker.
    func filesHits(_ raw: Data) {
        guard let page = try? JSONDecoder().decode(FilesHits.self, from: raw) else { return }
        fileHits[page.id]?(page.hits)
    }

    // MARK: 1.12

    /// Only while linked: a box that isn't reached right now is asked by SSH, as before.
    package var fsOps2: Bool { isOnline && caps.contains(LinkFsOps.cap) }

    /// In turns: each at most `LinkFsOps.applyMax` paths and `applyBytes` of them, so it stays
    /// under a frame from the client. The first turn the box refuses stops the rest.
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
            // As JSON carries it: quotes and commas, and a `"` or `\` escaped.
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

    /// 1.16: a ticket for one pipe session, for the remote command rsync gave `kore pipe`.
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

    /// 1.16 box to box: this box will take a pipe from `device` into `path`, with `ticket`.
    package func pipeExpect(ticket: Data, from device: UUID, path: String) async -> Result<Void, HostRefusal> {
        var args = ControlArgs(path: path)
        args.ticket = ticket.base64EncodedString()
        args.device = device.uuidString
        let result = await files(.pipeExpect, args)
        return result.ok ? .success(()) : .failure(refusal(result))
    }

    /// 1.16 box to box: this box copies `from` into `to` on `device` over a pipe, `ticket` the one
    /// that box expects; answered when its rsync ends (its status, 0: copied).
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

    /// One `fs.*` command: at once while linked, after the dial while it's connecting; a link that
    /// can't be reached says so at once rather than waiting.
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

    /// The box's words, or what's wrong in Kore's: a box from before 1.7 doesn't know the command.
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

/// What this Mac once ran on a box over SSH is asked of its kore-host now (the owner's rule: Kore
/// and kore-host collaborate, this Mac isn't the box's owner). A box that can't take the request
/// gets one plain line, never a shell instead.
package enum BoxRequests {
    /// Why `files` can't take a 1.12 request now: it isn't linked, its grant for this Mac isn't full
    /// (kore-host offers these on a full grant only; an update wouldn't help), or its kore-host is
    /// older (update it first).
    @MainActor package static func unanswered(_ files: any BoxFileSource) -> String {
        let name = NodeNames.name(files.alias)
        if let link = files as? HostConnection, !link.isOnline { return "\(name) isn't connected" }
        if let link = files as? HostConnection, link.control != .full, link.boxMinor >= 12 { return grantLine(name) }
        return updateLine(name)
    }

    package static func updateLine(_ name: String) -> String { "\(name) needs a kore-host update for this · Update it from its card" }
    package static func grantLine(_ name: String) -> String { "\(name) gives this Mac less than full control · set it up again" }
}
