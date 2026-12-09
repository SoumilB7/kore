import Foundation
import KoreCore
import LinkProtocol
import Observation

// Two-way sync of a box folder with a Mac folder the user picked for it, while that folder's box
// window is open, and with no window too for a pair that keeps syncing (`SyncPairList.keep`, the
// default). The Mac's side is watched with FSEvents, the box's by kore-host (`sync.watch`), each
// gathering changes for 0.3 s when quiet and wider while they keep coming (`SyncGather`); files
// move with rsync over the same SSH alias, every round through one held connection (`SyncChannel`). What both sides last agreed on (each file's size
// and whole-second mtime) is kept on disk, sorted, one line a file, and read as a stream: a change
// that brings a side to it is the sync's own write coming back, and is let go. A file changed on
// both sides since is kept twice: the Mac's in place, the box's beside it as `<name> (<box>).<ext>`.

// MARK: - Pairs

/// A box folder and the Mac folder it syncs with.
package struct SyncPair: Codable, Equatable, Hashable, Sendable {
    package var mac: String
    package var alias: String
    /// Absolute, on the box.
    package var box: String
    /// A box copy made for this pair just now (pairs from before box folders were picked): the
    /// first sync makes it the Mac's exactly.
    package var fresh: Bool?
    /// Keeps syncing with no window open (`SyncPairList.keep`); nil is on.
    package var background: Bool?
    /// Level 2, "Files + chats": the box's chats show here too, as mirrors (`ChatMirrorBatches`).
    /// Nil is files only.
    package var chats: Bool?

    package init(mac: String, alias: String, box: String, fresh: Bool? = nil, background: Bool? = nil, chats: Bool? = nil) {
        self.mac = mac
        self.alias = alias
        self.box = box
        self.fresh = fresh
        self.background = background
        self.chats = chats
    }

    /// Files + chats.
    package var syncsChats: Bool { chats == true }

    /// Syncs while no window is open.
    package var keepsSyncing: Bool { background != false }

    /// The same two folders (whatever else changed: `fresh` settled, `background` turned).
    package func sameFolders(_ other: SyncPair) -> Bool { mac == other.mac && alias == other.alias && box == other.box }
}

/// The pairs, in the `syncPairs` default.
package enum SyncPairs {
    static let key = "syncPairs"

    package static func all(_ defaults: UserDefaults = .standard) -> [SyncPair] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([SyncPair].self, from: data)) ?? []
    }

    package static func pair(mac: String, _ defaults: UserDefaults = .standard) -> SyncPair? { all(defaults).first { $0.mac == mac } }

    package static func pair(alias: String, box: String, _ defaults: UserDefaults = .standard) -> SyncPair? {
        all(defaults).first { sameBox($0.alias, alias) && $0.box == box }
    }

    /// Kept, in place of any pair for the same Mac folder or the same box folder.
    package static func save(_ pair: SyncPair, _ defaults: UserDefaults = .standard) {
        let pairs = all(defaults).filter { $0.mac != pair.mac && !(sameBox($0.alias, pair.alias) && $0.box == pair.box) } + [pair]
        defaults.set(try? JSONEncoder().encode(pairs), forKey: key)
    }

    package static func remove(alias: String, box: String, _ defaults: UserDefaults = .standard) {
        let pairs = all(defaults).filter { !(sameBox($0.alias, alias) && $0.box == box) }
        defaults.set(try? JSONEncoder().encode(pairs), forKey: key)
    }

    /// Whether two keys name one box: the same key, or its SSH alias and the KoreNet id its
    /// stores moved to (a pair kept by id, a window still on the alias).
    static func sameBox(_ a: String, _ b: String, directory: NodeDirectory = .shared) -> Bool {
        if a == b { return true }
        let entries = directory.all
        guard !entries.isEmpty else { return false }
        func key(_ k: String) -> String {
            if NodeDirectory.isNodeKey(k) { return k.lowercased() }
            return entries.values.first { $0.ssh == k }?.id.raw ?? k
        }
        return key(a) == key(b)
    }

    /// `path` is `folder` or under it.
    package static func within(_ path: String, _ folder: String) -> Bool {
        let path = trimmed(path), folder = trimmed(folder)
        return path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    private static func trimmed(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// The synced box folder `box` is inside (not itself), on the same box.
    package static func around(alias: String, box: String, in pairs: [SyncPair]) -> SyncPair? {
        pairs.first { sameBox($0.alias, alias) && $0.box != box && within(box, $0.box) }
    }

    /// Why `mac` can't sync with the box folder, before anything is asked of either side: one
    /// line naming the pair in the way. A Mac folder syncs with one box folder, never one inside or
    /// around another's, and a box folder inside or around a synced one doesn't sync again.
    package static func refusal(mac: URL, alias: String, box: String, in pairs: [SyncPair]) -> String? {
        refused(mac: mac, alias: alias, box: box, in: pairs)?.line
    }

    /// The pair in the way of syncing `mac` with the box folder, when another pair is (Unpair
    /// that first), not this very pair nor a folder that never syncs whole.
    package static func blocker(mac: URL, alias: String, box: String, in pairs: [SyncPair]) -> SyncPair? {
        refused(mac: mac, alias: alias, box: box, in: pairs)?.pair
    }

    private static func refused(mac: URL, alias: String, box: String, in pairs: [SyncPair]) -> (line: String, pair: SyncPair?)? {
        let path = mac.standardizedFileURL.path, real = realPath(path)
        let home = realPath(FileManager.default.homeDirectoryForCurrentUser.path)
        if real == "/" || real == home { return ("Pick a project folder, not \(shown(mac: path))", nil) }
        for pair in pairs {
            let other = realPath(pair.mac), with = "\(shown(box: pair.box)) on \(NodeNames.name(pair.alias))"
            let same = sameBox(pair.alias, alias)
            if same, pair.box == box { return ("Already synced locally to \(shown(mac: pair.mac))", nil) }
            if real == other { return ("\(shown(mac: pair.mac)) already syncs with \(with)", pair) }
            if within(real, other) { return ("Inside \(shown(mac: pair.mac)), which syncs with \(with)", pair) }
            if within(other, real) { return ("Holds \(shown(mac: pair.mac)), which syncs with \(with)", pair) }
            if same, within(box, pair.box) || within(pair.box, box) {
                return ("\(shown(box: pair.box)) on \(NodeNames.name(alias)) syncs with \(shown(mac: pair.mac))", pair)
            }
        }
        return nil
    }

    /// `~/Desktop/app`.
    package static func shown(mac: String) -> String { (mac as NSString).abbreviatingWithTildeInPath }

    /// `~/Code/app` for `/home/<user>/Code/app` (and `/root/…`), else the path.
    package static func shown(box: String) -> String {
        if box.hasPrefix("/root/") { return "~/" + box.dropFirst("/root/".count) }
        guard box.hasPrefix("/home/") else { return box }
        let parts = box.dropFirst("/home/".count).split(separator: "/", maxSplits: 1)
        return parts.count == 2 ? "~/" + parts[1] : box
    }
}

// MARK: - The box's end

/// How the sync reaches the box's files: over SSH, rsync's name for a path there, and a shell
/// there. No name ever becomes part of a remote command's text: paths and names go as separate
/// words, each quoted by `ShellQuote.single` (the box's shell reads rsync's remote paths too).
package struct SyncBox: Sendable {
    package let alias: String
    /// Where new copies go; nil: `~/Code` on the box.
    package let base: String?
    /// Through `BoxSSH` (a real box): the route the tailnet takes now, decided at each use. Nil:
    /// `program` as it is (tests' stand-ins).
    private let routed: Bool
    /// The ssh program and Kore's options; `extra` goes after the alias's options and the route.
    private let program: [String]
    private let extra: [String]
    /// The box's link, for rsync over KoreNet (`BoxPipe`): asked at each spawn. Nil: SSH only.
    package var pipe: PipeLink?

    /// A box's pipe as a spawn asks it: whether one goes now, and rsync's `-e` for one.
    package struct PipeLink: Sendable {
        package var usable: @MainActor @Sendable () -> Bool
        package var eCommand: @MainActor @Sendable () -> String?
        /// Why nothing can be copied with it now, for a box with no SSH; nil: it can, or will be.
        package var noWay: @MainActor @Sendable () -> String?
        /// Why its link, up on KoreNet, can't carry a copy now (the box's kore-host serves no
        /// pipes): said in place of SSH's failure, the way a copy took instead.
        package var needs: @MainActor @Sendable () -> String?

        package init(
            usable: @escaping @MainActor @Sendable () -> Bool, eCommand: @escaping @MainActor @Sendable () -> String?,
            noWay: @escaping @MainActor @Sendable () -> String? = { nil }, needs: @escaping @MainActor @Sendable () -> String? = { nil }
        ) {
            self.noWay = noWay
            self.needs = needs
            self.usable = usable
            self.eCommand = eCommand
        }
    }

    package static let sshOptions = ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]

    /// `ssh <alias>`, the user's own config and agent, on the route the tailnet takes now
    /// (`BoxSSH`). Nil for an alias that isn't one.
    package static func ssh(_ alias: String, program: String = SSHTransport.ssh) -> SyncBox? {
        guard validAlias(alias), BoxAddress(alias) != nil else { return nil }
        return SyncBox(alias: alias, base: nil, routed: true, program: [program] + sshOptions, extra: [])
    }

    /// The box a connection reaches: over a pipe while its link is on KoreNet (owner, 2026-11-24:
    /// then always, even where SSH would work), else over its SSH alias. A box with no SSH alias
    /// (claimed over the tailnet) copies only over a pipe. Nil: neither could ever reach it.
    @MainActor package static func box(_ connection: HostConnection) -> SyncBox? {
        // Linked on KoreNet without pipes, nothing is copied over SSH (the owner, 0.3.10: SSH only
        // while the link is down): the copy says the box needs an update, and Update goes over KoreNet.
        let link = PipeLink(
            usable: { [weak connection] in connection.map(BoxPipe.usable) ?? false },
            eCommand: { [weak connection] in connection.flatMap(BoxPipe.eCommand) },
            noWay: { [weak connection] in connection.flatMap(BoxPipe.needsUpdate) },
            needs: { [weak connection] in connection.flatMap(BoxPipe.needsUpdate) })
        let sshAlias = NodeDirectory.isNodeKey(connection.alias) ? NodeDirectory.shared.sshAlias(forKey: connection.alias) : connection.alias
        if let sshAlias, var box = ssh(sshAlias) {
            box.pipe = link
            return box
        }
        guard NodeDirectory.isNodeKey(connection.alias), BoxPipe.missing(connection) == nil else { return nil }
        var box = SyncBox(alias: connection.alias, base: nil, routed: false, program: ["/usr/bin/false"], extra: [])
        box.pipe = link
        box.pipe?.noWay = { [weak connection] in connection.flatMap(BoxPipe.needsUpdate) ?? connection.flatMap(BoxPipe.missing) }
        return box
    }

    /// Why a box with no SSH can't be copied with now (its kore-host or rsync serves no pipes).
    @MainActor package var noWay: String? { pipe?.noWay() }

    /// A stopped copy's one line: on a box linked over KoreNet whose kore-host serves no pipes
    /// nothing went (never SSH then), so what would carry it (0.3.10: "can't be reached over
    /// SSH" with the box linked); anything else as `BoxCopyWords` says it.
    @MainActor package func stopped(status: Int32, said: String) -> String {
        if let needs = pipe?.needs() { return needs }
        return BoxCopyWords.line(why(status: status, said: said), box: NodeNames.name(alias))
    }

    /// Why it stopped, as this route says: over a pipe (KoreNet) SSH had no part in it, so rsync's
    /// "unexpected end of file" is the pipe's end, never "can't be reached over SSH" (2026-12-05).
    @MainActor package func why(status: Int32, said: String) -> BoxCopyWords.Why {
        BoxCopyWords.why(status: status, said: said, overPipe: overPipe)
    }

    /// Whether this spawn would go over a pipe: no SSH master, shell or alias is needed then.
    @MainActor package var overPipe: Bool { pipe?.usable() ?? false }

    /// The ssh program and its options, before `--` and the alias: for a real box, `BoxSSH`'s
    /// words now (its route decided as this is read: each spawn reads it once).
    var ssh: [String] {
        (routed ? BoxSSH.head(alias, program: program[0], options: Array(program.dropFirst())) : program) + extra
    }

    /// The host ssh and rsync are given: the alias, or a typed destination's host (its user and
    /// port are options in `ssh`).
    var host: String { BoxSSH.host(alias) }

    /// Through another ssh program (tests: one that runs the command here, as sshd's shell would).
    package static func via(_ program: String, alias: String, base: String?) -> SyncBox {
        SyncBox(alias: alias, base: base, routed: false, program: [program], extra: [])
    }

    /// An SSH alias (letters, digits, `.`, `_`, `-`, not starting with `-`), or `user@host[:port]`
    /// made of the same (`BoxAddress`).
    package static func validAlias(_ alias: String) -> Bool { BoxAddress.valid(alias) }

    /// rsync's name for a path on the box: the alias, then the path quoted for the box's shell.
    package func spec(_ path: String) -> String { host + ":" + ShellQuote.single(path) }

    /// `remoteTimeout`: the box's rsync gives up after that many seconds without I/O too (the
    /// Mac's openrsync never passes its own `--timeout` on to the box's). `low`: this Mac's own
    /// side only; the box sets its own processes' priority (the owner's rule: this Mac doesn't
    /// own the box), so nothing here nices a process there.
    /// Over a pipe: the box runs its rsync niced with its own timeout, and takes no `--rsync-path`.
    @MainActor package func rsyncOptions(_ low: Bool, remoteTimeout: Int? = nil) -> [String] {
        // A pipe that can't be had ends at once: never SSH instead (its alias may name a dead address).
        if let pipe, pipe.usable() { return ["-e", pipe.eCommand() ?? "/usr/bin/false"] }
        // Linked on KoreNet without pipes: never SSH either (`stopped` says it needs an update).
        if pipe?.needs() != nil { return ["-e", "/usr/bin/false"] }
        return ["-e", sshCommand] + (remoteTimeout.map { ["--rsync-path=rsync --timeout=\($0)"] } ?? [])
    }

    /// `-e`'s command: rsync splits it at spaces, so a word with one (a socket path under
    /// Application Support) is quoted, as both openrsync and rsync 3 read it.
    var sshCommand: String {
        (ssh + ["--"]).map { $0.contains(where: { " '\"\\".contains($0) }) ? ShellQuote.single($0) : $0 }.joined(separator: " ")
    }

    /// The box as a held connection knows it: the same whatever route the tailnet takes now.
    var channelKey: String { (program + extra + ["--", host]).joined(separator: "\u{0}") }

    /// Through a master connection's socket (`SyncChannel`): each ssh this box runs rides it, no
    /// key exchange of its own. With no master there (not up yet, or gone), ssh connects itself.
    func through(socket: String) -> SyncBox {
        var box = SyncBox(alias: alias, base: base, routed: routed, program: program, extra: extra + ["-o", "ControlMaster=no", "-o", "ControlPath=" + socket])
        box.pipe = pipe
        return box
    }

    /// The master connection's command: `ssh -M` on `socket`, its one session a remote `cat` that
    /// ends when Kore closes its stdin (or Kore ends), the master with it.
    func masterArgv(socket: String) -> [String] {
        ssh + ["-M", "-o", "ControlPath=" + socket, "-o", "ControlPersist=no", "--", host, "cat >/dev/null"]
    }

    /// Runs `script` under sh on the box, `args` as `$1`…, `input` on its stdin.
    package func shell(_ script: String, _ args: [String] = [], input: Data? = nil, low: Bool = false) async -> SyncProcess.Output {
        let argv = shellArgv(script, args)
        return await SyncProcess.run(argv[0], Array(argv.dropFirst()), input: input, low: low)
    }

    /// The whole command line that runs `script` on the box: ssh, its options, `--`, the host,
    /// and the script and each argument quoted for the box's shell.
    func shellArgv(_ script: String, _ args: [String] = []) -> [String] {
        let command = "sh -c " + ShellQuote.single(script) + " sh" + args.map { " " + ShellQuote.single($0) }.joined()
        return ssh + ["--", host, command]
    }
}

/// A process run to its end: rsync, ssh, git, sort.
package enum SyncProcess {
    package struct Output: Sendable {
        package var status: Int32
        package var out: String
        package var err: String
        /// The last line it said, for a notice.
        package var said: String {
            (err + "\n" + out).split(whereSeparator: \.isNewline).last.map(String.init) ?? "exit \(status)"
        }
    }

    /// Its output goes to files, not pipes: a pipe's end inherited by a process spawned at the
    /// same moment would hold a read open past this one's exit.
    package static func run(_ executable: String, _ arguments: [String], input: Data? = nil, low: Bool = false, environment: [String: String]? = nil) async -> Output {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kore-sync-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let outURL = scratch.appendingPathComponent("out"), errURL = scratch.appendingPathComponent("err"), inURL = scratch.appendingPathComponent("in")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        FileManager.default.createFile(atPath: inURL.path, contents: input ?? Data())
        guard let out = try? FileHandle(forWritingTo: outURL), let err = try? FileHandle(forWritingTo: errURL),
            let stdin = try? FileHandle(forReadingFrom: inURL)
        else { return Output(status: -1, out: "", err: "couldn't open a scratch file") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new } }
        process.qualityOfService = low ? .utility : .userInitiated
        process.standardOutput = out
        process.standardError = err
        process.standardInput = stdin
        let status: Int32 = await withCheckedContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: -1)
            }
        }
        for handle in [out, err, stdin] { try? handle.close() }
        func text(_ url: URL) -> String { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } ?? "" }
        return Output(status: status, out: text(outURL), err: text(errURL))
    }

}

// MARK: - Batches

/// rsync's `--files-from` lists go in batches: the Mac's openrsync stalls sending a long one to
/// the box (61k paths never finished; 20k took 10 s, 2k 4 s), so no list it's given holds more
/// than `size` paths. Batches run one after another; a list is read in pieces, never held whole.
enum SyncBatch {
    package static let size = 5_000

    /// Runs `run` on `list` (a path a line) cut into files of at most `size` lines in `scratch`,
    /// each with its count of lines; a batch's file goes once it ran. False at the first batch
    /// that fails (none after it runs); an empty list runs none. Throws when the list can't be
    /// read or a batch written whole (a full disk): no batch runs on part of its paths.
    static func each(_ list: URL, in scratch: URL, size: Int = size, _ run: @Sendable (URL, Int) async -> Bool) async throws -> Bool {
        let reader = try FileHandle(forReadingFrom: list)
        defer { try? reader.close() }
        let size = max(1, size)
        var batch: (url: URL, handle: FileHandle)?
        defer {
            if let batch {
                try? batch.handle.close()
                try? FileManager.default.removeItem(at: batch.url)
            }
        }
        var lines = 0
        /// The batch's last line has no newline yet.
        var open = false
        func write(_ bytes: Data) throws {
            guard !bytes.isEmpty else { return }
            open = bytes.last != 10
            if batch == nil {
                let url = scratch.appendingPathComponent("batch-\(UUID().uuidString).txt")
                FileManager.default.createFile(atPath: url.path, contents: nil)
                batch = (url, try FileHandle(forWritingTo: url))
            }
            try batch?.handle.write(contentsOf: bytes)
        }
        func send(_ count: Int) async throws -> Bool {
            guard let done = batch else { return true }
            batch = nil
            defer { try? FileManager.default.removeItem(at: done.url) }
            try done.handle.close()
            return await run(done.url, count)
        }
        while let piece = try reader.read(upToCount: 64 * 1024), !piece.isEmpty {
            // Where in this piece each batch ends: just past its `size`th newline.
            var ends: [Int] = []
            piece.withUnsafeBytes { bytes in
                for (i, byte) in bytes.enumerated() where byte == 10 {
                    lines += 1
                    if lines == size {
                        ends.append(i + 1)
                        lines = 0
                    }
                }
            }
            var from = 0
            for end in ends {
                try write(piece.subdata(in: piece.startIndex + from..<piece.startIndex + end))
                guard try await send(size) else { return false }
                from = end
            }
            try write(piece.subdata(in: piece.startIndex + from..<piece.endIndex))
        }
        // The last batch, a last line without its newline counted.
        return try await send(lines + (open ? 1 : 0))
    }
}

// MARK: - Line files

/// "path\tsize\tmtime" a line, sorted by the path's bytes (sort(1) under LC_ALL=C): the agreed
/// list and the two sides' lists are read as streams, never held whole.
enum SyncLines {
    /// 0.3.14: a fourth field, the content hash, where one is known.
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

    /// sort(1) under LC_ALL=C, waited for here (off the main thread).
    static func sortNow(_ file: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sort")
        process.arguments = ["-o", file.path, file.path]
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        process.qualityOfService = .utility
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return }
        process.waitUntilExit()
    }

    /// Reads a line file in pieces.
    final class Reader {
        private let handle: FileHandle?
        private var buffer = Data()
        private var done = false

        init(_ url: URL) { handle = try? FileHandle(forReadingFrom: url) }
        deinit { try? handle?.close() }

        func next() -> (String, SyncStat)? {
            while true {
                if let end = buffer.firstIndex(of: 10) {
                    let line = String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...end)
                    if let entry = SyncLines.parse(Substring(line)) { return entry }
                    continue
                }
                guard !done, let handle, let more = try? handle.read(upToCount: 64 * 1024), !more.isEmpty else {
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

    /// Writes a line file, buffered.
    final class Writer {
        let url: URL
        private let handle: FileHandle?
        private var buffer = Data()

        init(_ url: URL) {
            self.url = url
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try? FileHandle(forWritingTo: url)
        }

        func write(_ path: String, _ stat: SyncStat) { raw(SyncLines.line(path, stat)) }

        func raw(_ text: String) {
            buffer.append(Data(text.utf8))
            if buffer.count > 64 * 1024 { flush() }
        }

        private func flush() {
            try? handle?.write(contentsOf: buffer)
            buffer = Data()
        }

        func close() {
            flush()
            try? handle?.close()
        }
    }
}

/// What both sides last agreed on, on disk under `Kore/hosts/<alias>/sync/`.
package final class SyncManifest: @unchecked Sendable {
    package let url: URL

    package init(url: URL) { self.url = url }

    package var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// The entries for these paths and anything under them (as folders), and how many entries
    /// there are in all: one pass, each line checked against the set by its own path and its
    /// folders (hashed, never against every path).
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

    /// Writes changes in as a stream: a stat, or nil to drop the path.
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
        replace(with: next)
    }

    /// 0.3.14: the agreed files as a hash tree (`SyncFolders`), to compare with the box's.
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

// MARK: - A pair's sync

/// One pair's sync while something holds it (its box window, or `SyncPairList.keep`): nothing of
/// it runs otherwise. Rounds are decided
/// off the main thread; only their outcome comes back to it.
///
/// It never deletes in bulk on its own: a side that's missing or empty, or a round that would
/// delete more than half of what was agreed (10 files or more), stops with one line and waits for
/// `allowDeletes()`. A path one side leaves out because of an ignore rule is never deleted on the
/// other. On a Mac volume that ignores case, names are compared as it does: a rename that changes
/// only case is a rename, and two box names that differ only by case are left alone.
@MainActor @Observable
package final class HostSync {
    package let pair: SyncPair
    /// One quiet line for the box window: both kept, the box not watching, or why it paused.
    package private(set) var notice: String?
    /// The box watches its copy; when it can't, it lists again on `refresh()`.
    package private(set) var boxWatches = true
    /// A round stopped before deleting this many files: `allowDeletes()` lets it go on.
    package private(set) var askDeletes: Int?

    @ObservationIgnored private let connection: HostConnection
    /// The box's link the sync runs on.
    package var link: HostConnection { connection }
    @ObservationIgnored private let box: SyncBox
    @ObservationIgnored private let tree: SyncTree
    @ObservationIgnored private let manifest: SyncManifest
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let scratch: URL
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let caseless: Bool
    @ObservationIgnored private var watcher: FolderWatcher?
    /// The box's held connection while the sync runs (nil: each round connects on its own).
    @ObservationIgnored package private(set) var channel: SyncChannel?
    @ObservationIgnored private let channelFolder: URL
    /// Rounds share one held connection (tests and the measurement: off, each round its own).
    @ObservationIgnored var heldConnection = true
    /// The Mac's changes gather 0.3 s when quiet (the watch's latency), wider while they keep coming.
    @ObservationIgnored package private(set) var gather = SyncGather()
    /// The wait past the watch's latency, while a gather is wider than it.
    @ObservationIgnored private var gathering: Task<Void, Never>?
    /// The clock the gather reads (tests: their own).
    @ObservationIgnored package var now: () -> TimeInterval = SyncClock.now
    @ObservationIgnored private var macPending: Set<String> = []
    /// The box's changes: a file's stat, or nil once it's gone.
    @ObservationIgnored private var boxPending: [String: SyncStat?] = [:]
    /// The box's whole list while its pieces arrive, then while it waits its turn.
    @ObservationIgnored private var listing: SyncLines.Writer?
    @ObservationIgnored private var listed: URL?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var started = false
    /// The whole lists were compared on this link: changes may go one by one.
    @ObservationIgnored private var compared = false
    /// 0.3.14: the box's watch whose whole list was compared here: after a drop it's taken up
    /// again by its id, with no list (nil: a fresh watch, its whole list, is due).
    @ObservationIgnored private var resumeFrom: String?
    /// The id the box gave the watch now listing.
    @ObservationIgnored private var watchId: String?
    /// The box's messages of watch `counted` had here, from its whole list's first: a watch taken
    /// up again sends those after them again (the link that dropped may have lost some).
    @ObservationIgnored private var counted: String?
    @ObservationIgnored private var seen = 0
    @ObservationIgnored private var everWatched = false
    /// After a drop with nothing to take up, the whole list waits until the link has stayed up
    /// this long: a flapping link lists once it holds, not at each redial.
    @ObservationIgnored package var stableAfter: Duration = .seconds(30)
    @ObservationIgnored private var steady: Task<Void, Never>?
    /// What came for this pair (tests; the log): `sync.changed` bytes, whole lists, watches taken up.
    @ObservationIgnored private(set) var syncBytes = 0
    @ObservationIgnored private(set) var wholeLists = 0
    @ObservationIgnored package private(set) var resumes = 0
    /// 0.3.14 (`SyncTreeWire`): this Mac's content hashes, read only for a file whose time moved.
    @ObservationIgnored private let hashes = SyncHashCache()
    /// The box's root compared with the agreed tree, and (when they differ) the folders asked.
    @ObservationIgnored private var descent: Task<Void, Never>?
    /// The box couldn't say its tree (an answer missing, a folder too big): lists as before.
    @ObservationIgnored private var treeOff = false
    /// Off: the whole list always (tests: as with a box from before trees).
    @ObservationIgnored package var trees = true
    /// Tree compares (tests; the log): roots heard, roots equal, `sync.tree` asks, files they listed.
    @ObservationIgnored private(set) var treeRoots = 0
    @ObservationIgnored private(set) var treeEqual = 0
    @ObservationIgnored private(set) var treeAsks = 0
    @ObservationIgnored private(set) var treeFiles = 0
    /// Folders one `sync.tree` asks for at most.
    static let treeAsk = 500
    /// Files this Mac read for a hash (tests).
    var macHashed: Int { hashes.hashed }
    /// No round, list, compare or gathered change under way (tests).
    package var idle: Bool { !running && listing == nil && descent == nil && listed == nil && gathering == nil && macPending.isEmpty && boxPending.isEmpty }
    /// The Mac's watch said these paths (tests: FSEvents come in order, so a mark heard means every
    /// event before it has come).
    @ObservationIgnored var macHeard: (([String]) -> Void)?
    /// The next round may delete in bulk (the user said so).
    @ObservationIgnored private var deletesAllowed = false
    /// Files moved either way so far, and rounds run (tests: an echo would add to them).
    @ObservationIgnored package private(set) var carried = 0
    @ObservationIgnored package private(set) var rounds = 0
    /// After each round (tests).
    @ObservationIgnored var onRound: (() -> Void)?
    /// The Mac's watch latency: changes gathered for this long go together.
    @ObservationIgnored package var settle: TimeInterval = 0.3
    /// Runs one rsync of a round (tests: a stand-in that records each argv).
    @ObservationIgnored var runRsync: @Sendable (_ arguments: [String], _ low: Bool) async -> SyncProcess.Output = {
        await SyncProcess.run("/usr/bin/rsync", $0, low: $1)
    }
    /// Paused on a box SSH can't reach: the next route change, link up or `routeRetry` tries again.
    @ObservationIgnored private(set) var waitingRoute = false
    @ObservationIgnored private var routeRetryTask: Task<Void, Never>?
    /// A round waiting for a slot on the box's pipes (`PipeSlots`): a stop ends the wait.
    @ObservationIgnored private var slotWait: Task<Bool, Never>?
    /// Its slots (tests: their own).
    @ObservationIgnored package var slots: PipeSlots = .shared
    @ObservationIgnored private var routeObserver: NSObjectProtocol?
    /// While it waits, it tries again this often anyway (a box that answers again by itself).
    static var routeRetry: Duration = .seconds(60)

    /// Paths one rsync's list holds at most (tests: fewer).
    @ObservationIgnored var batch = SyncBatch.size

    /// The pairs syncing now, by Mac folder: one sync per pair, however its windows come and go.
    static var live: [String: HostSync] {
        get { SyncPairList.shared.live }
        set { SyncPairList.shared.live = newValue }
    }
    /// A round is carrying files now (the row's quiet dot).
    package private(set) var carrying = false

    /// Nil for a pair whose alias isn't one (`SyncBox.validAlias`).
    package init?(pair: SyncPair, connection: HostConnection, box: SyncBox? = nil, root: URL = HostCache.root(), defaults: UserDefaults = .standard) {
        guard let box = box ?? .box(connection) ?? .ssh(pair.alias) else { return nil }
        self.pair = pair
        self.connection = connection
        self.box = box
        self.defaults = defaults
        channelFolder = SyncChannel.folder(root: root)
        tree = SyncTree(root: URL(fileURLWithPath: pair.mac))
        caseless = tree.caseless
        let files = Self.files(pair, root: root)
        folder = files.manifest.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        manifest = SyncManifest(url: files.manifest)
        scratch = files.scratch
    }

    /// A pair's agreed list and scratch folder on this Mac.
    static func files(_ pair: SyncPair, root: URL) -> (manifest: URL, scratch: URL) {
        let folder = HostCache(alias: pair.alias, root: root).folder.appendingPathComponent("sync", isDirectory: true)
        let name = HostCache.safe(StableID.of(pair.mac + "\n" + pair.box, prefix: "p_"))
        return (folder.appendingPathComponent(name + ".tsv"), folder.appendingPathComponent(name + ".work", isDirectory: true))
    }

    private var key: String { "sync:" + pair.mac }

    package func start() {
        guard !started else { return }
        // Another sync of this pair (a window closed and opened again quickly) ends first.
        Self.live[pair.mac]?.stop()
        Self.live[pair.mac] = self
        started = true
        // A round cut short (Kore quit) leaves its scratch files: none of them is used again.
        try? FileManager.default.removeItem(at: scratch)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let real = realPath(pair.mac)
        let base = real.hasSuffix("/") ? real : real + "/"
        watcher = FolderWatcher(URL(fileURLWithPath: pair.mac), latency: settle) { [weak self] paths in
            guard let self else { return }
            var heard: [String] = []
            for path in paths where path.hasPrefix(base) {
                let relative = String(path.dropFirst(base.count))
                // A changed `.gitignore` is read again before the next round decides anything.
                self.tree.forget(relative)
                self.macPending.insert(relative)
                heard.append(relative)
            }
            self.macHeard?(heard)
            self.gathered()
        }
        // Over a pipe there's no SSH to hold (and an alias may lead nowhere while KoreNet is up).
        if heldConnection, !box.overPipe, box.noWay == nil { channel = SyncChannel.open(box, folder: channelFolder) }
        connection.onSync(pair.box) { [weak self] raw in self?.received(raw) }
        connection.onSnapshot(key) { [weak self] in self?.linkUp() }
        connection.onLink(key) { [weak self] up in if !up { self?.linkLost() } }
        routeObserver = NotificationCenter.default.addObserver(forName: SSHTailnetRoute.changed, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.resume() }
        }
        if connection.isOnline { watch() }
    }

    /// Everything stops: the Mac's watch, the box's, and what was waiting. A round under way
    /// finishes its copy but changes nothing after.
    /// Started and not stopped since.
    package var isRunning: Bool { started }

    package func stop() {
        guard started else { return }
        started = false
        if Self.live[pair.mac] === self { Self.live[pair.mac] = nil }
        watcher?.stop()
        watcher = nil
        gathering?.cancel()
        gathering = nil
        steady?.cancel()
        steady = nil
        descent?.cancel()
        descent = nil
        channel?.close()
        channel = nil
        routeRetryTask?.cancel()
        routeRetryTask = nil
        slotWait?.cancel()
        slotWait = nil
        waitingRoute = false
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        connection.onSync(pair.box, nil)
        connection.onSnapshot(key, nil)
        connection.onLink(key, nil)
        if connection.isOnline {
            let folder = pair.box, connection = connection
            Task { _ = await connection.command { HostWire.syncUnwatch(id: $0, folder: folder) } }
        }
        macPending = []
        boxPending = [:]
        listing?.close()
        listing = nil
        listed = nil
    }

    /// 1.10: changes this Mac's side still has to carry (waiting, a round under way, a list
    /// coming): 0 once it has caught up with all it was told. A move waits for 0 (`ChatMoves.flush`).
    package var unsettled: Int {
        guard started else { return 0 }
        return macPending.count + boxPending.count + (running ? 1 : 0) + (listing != nil || listed != nil ? 1 : 0)
    }

    /// The Mac's changes came (after the watch's latency): they go now when quiet, or after the
    /// rest of a wider gather while they keep coming.
    private func gathered() {
        guard started, gathering == nil else { return }
        // The watch held them its latency already: the change came about then.
        let wait = gather.delay(at: now() - gather.quiet) - gather.quiet
        guard wait > 0 else { return kick() }
        gathering = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.gathering = nil
            self.kick()
        }
    }

    /// What's gathered goes now (a move waits on it: `ChatMoves.flush`).
    func hurry() {
        guard gathering != nil else { return }
        gathering?.cancel()
        gathering = nil
        kick()
    }

    /// The box can't watch its copy: it lists it again now (the window came forward, a turn ended).
    package func refresh() {
        guard started, !boxWatches, listing == nil, listed == nil, connection.isOnline else { return }
        watch()
    }

    /// The user's OK for the bulk delete a round stopped at: the lists are compared again, and
    /// that round may delete.
    package func allowDeletes() {
        guard started, askDeletes != nil else { return }
        askDeletes = nil
        deletesAllowed = true
        notice = nil
        watch()
    }

    /// The link came (back). The first time, the box's whole list; after a drop, the box's watch
    /// taken up again where it was, or (nothing to take up) the whole list once the link holds.
    private func linkUp() {
        // A held connection from before a drop may be dead.
        waitingRoute = false
        channel?.renew()
        steady?.cancel()
        steady = nil
        guard everWatched else { return watch() }
        if let id = resumeFrom { return takeUp(id) }
        listWhenSteady()
    }

    /// The link went: nothing goes one by one until the box's side is known again.
    private func linkLost() {
        guard started else { return }
        steady?.cancel()
        steady = nil
        compared = false
        listing?.close()
        listing = nil
        descent?.cancel()
        descent = nil
    }

    /// The box's watch from before the drop, by its id: what changed meanwhile comes, no list.
    private func takeUp(_ id: String) {
        let folder = pair.box, connection = connection, seen = counted == id ? self.seen : 0
        Task { [weak self] in
            let result = await connection.command { HostWire.syncWatch(id: $0, folder: folder, watch: id, seen: seen) }
            guard let self, self.started, connection.isOnline else { return }
            // Not kept there (it ended, or the box restarted): the whole list, once the link holds.
            if !result.ok {
                self.resumeFrom = nil
                self.listWhenSteady()
            }
        }
    }

    private func listWhenSteady() {
        steady?.cancel()
        let wait = stableAfter
        steady = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, self.started, self.connection.isOnline else { return }
            self.steady = nil
            self.watch()
        }
    }

    /// Asks the box to watch (or list) its copy: its whole list follows.
    private func watch() {
        compared = false
        everWatched = true
        resumeFrom = nil
        watchId = nil
        listing?.close()
        listing = nil
        descent?.cancel()
        descent = nil
        // 0.3.14: a box that keeps hash trees says its root (no agreed list yet: everything differs,
        // and the first compare lists it all, with hashes).
        let tree = trees && !treeOff && connection.caps.contains(SyncTreeWire.cap)
        let folder = pair.box, connection = connection
        Task { [weak self] in
            let result = await connection.command { HostWire.syncWatch(id: $0, folder: folder, watch: "", tree: tree) }
            if !result.ok, let self, self.started {
                self.notice = result.code == .invalid ? "\(NodeNames.name(self.pair.alias)) can't sync yet · update it" : result.message ?? "Sync paused"
            }
        }
    }

    /// `~/Code/x` as the box window shows it.
    private var shownBox: String { SyncPairs.shown(box: pair.box) }

    private var shownMac: String { SyncPairs.shown(mac: pair.mac) }

    private func received(_ raw: Data) {
        guard started, let changed = HostWire.syncChanged(raw) else { return }
        syncBytes += raw.count
        if changed.resumed != true {
            // A whole list's first message (its id is new here) starts the count.
            if let id = changed.watch, id != counted { (counted, seen) = (id, 0) }
            seen += 1
        }
        // The box took its watch up again: on from where the lists were compared.
        if changed.resumed == true {
            resumes += 1
            compared = true
            resumeFrom = changed.watch ?? resumeFrom
            return kick()
        }
        // 0.3.14: the whole list as the box's hash tree's root: compared, and only what differs asked.
        if changed.all == true, let root = changed.tree {
            listing?.close()
            listing = nil
            boxWatches = changed.watching ?? true
            return compare(root: root, watch: changed.watch)
        }
        // Every path the box names is checked here: relative, plain parts, no control characters.
        // One that isn't is dropped and said once.
        let valid = changed.paths.filter { SyncPath.valid($0.p) }
        if valid.count < changed.paths.count { notice = "\(NodeNames.name(pair.alias)) sent a path outside the folder" }
        // A carry's landing on the box (an older kore-host lists it) never syncs.
        let paths = valid.filter { !SyncPath.inLanding($0.p) }
        if changed.all == true {
            if changed.missing == true {
                listing?.close()
                listing = nil
                notice = "Sync paused · \(shownBox) is missing on \(NodeNames.name(pair.alias))"
                return
            }
            if let capped = changed.capped {
                // Too many files to list: no round runs on part of a list.
                listing?.close()
                listing = nil
                notice = "Sync paused · over \(capped.formatted()) files on \(NodeNames.name(pair.alias))"
                return
            }
            if listing == nil { listing = SyncLines.Writer(scratch.appendingPathComponent("box-\(UUID().uuidString).tsv")) }
            for path in paths where !(path.gone ?? false) {
                listing?.write(path.p, SyncStat(size: path.s ?? 0, mtime: path.m ?? 0, hash: path.h))
            }
            guard changed.more != true, let writer = listing else { return }
            writer.close()
            listing = nil
            if let old = listed { try? FileManager.default.removeItem(at: old) }
            listed = writer.url
            wholeLists += 1
            watchId = changed.watch
            boxWatches = changed.watching ?? true
            if !boxWatches {
                let limit = changed.limit.map { $0.formatted() } ?? "?"
                notice = "\(NodeNames.name(pair.alias)) can't watch \((changed.folders ?? 0).formatted())+ folders (limit \(limit)) · syncs on focus"
            }
        } else {
            for path in paths {
                boxPending[path.p] = path.gone == true ? .some(nil) : .some(SyncStat(size: path.s ?? 0, mtime: path.m ?? 0, hash: path.h))
            }
        }
        kick()
    }

    /// One round at a time: the whole lists when they're due, else what changed. Box changes that
    /// came while a whole round waited stay for the round after it.
    private func kick() {
        // A change to carry with the link down and nothing dialling it (a kept sync, no window):
        // the sync is the need that dials it.
        if started, !connection.isOnline { connection.need() }
        guard started, !running, listing == nil, descent == nil, connection.isOnline else { return }
        if let file = listed {
            listed = nil
            macPending = []
            running = true
            let id = watchId
            Task {
                await self.whole(file)
                self.compared = true
                // Compared with this watch's list: a drop from here takes it up again.
                if self.connection.isOnline { self.resumeFrom = id }
                self.finished()
            }
        } else if compared, gathering == nil, !macPending.isEmpty || !boxPending.isEmpty {
            if !macPending.isEmpty { gather.sent(at: now()) }
            let mac = macPending, boxSide = boxPending
            macPending = []
            boxPending = [:]
            running = true
            Task {
                await self.changes(mac: mac, box: boxSide)
                self.finished()
            }
        }
    }

    /// 0.3.14: the box's root against the agreed tree. Equal: the box has what was agreed, and its
    /// list is the agreed one. Else the folders whose hashes differ, a level at a time; the box's
    /// list is theirs plus the agreed files under the folders that match.
    private func compare(root: String, watch id: String?) {
        descent?.cancel()
        let manifest = manifest, scratch = scratch, folder = pair.box, connection = connection
        descent = Task { [weak self] in
            let ours = await Task.detached(priority: .utility) { manifest.folders() }.value
            guard let self, !Task.isCancelled, self.started else { return }
            self.treeRoots += 1
            var listed: [String: SyncFolders.Listing] = [:]
            var equal: Set<String> = []
            if ours.root == root {
                equal.insert("")
                self.treeEqual += 1
            } else {
                var todo = [""]
                while !todo.isEmpty {
                    let ask = Array(todo.prefix(Self.treeAsk))
                    let (result, raw) = await connection.commandRaw { HostWire.syncTree(id: $0, folder: folder, watch: id, folders: ask) }
                    guard !Task.isCancelled, self.started else { return }
                    guard result.ok, let raw, let answer = HostWire.syncTreeReply(raw), !answer.isEmpty else { return self.treeFailed() }
                    self.treeAsks += 1
                    self.syncBytes += raw.count
                    todo.removeAll { answer[$0] != nil }
                    for (path, value) in answer {
                        guard let listing = value else { continue }
                        listed[path] = listing
                        self.treeFiles += listing.files.count
                        for (name, digest) in listing.folders {
                            let sub = path.isEmpty ? name : path + "/" + name
                            if ours.digest(sub) == digest { equal.insert(sub) } else { todo.append(sub) }
                        }
                    }
                }
            }
            let file = scratch.appendingPathComponent("box-\(UUID().uuidString).tsv")
            let (listedNow, equalNow) = (listed, equal)
            await Task.detached(priority: .utility) { Self.treeList(manifest: manifest, listed: listedNow, equal: equalNow, into: file) }.value
            guard !Task.isCancelled, self.started else {
                try? FileManager.default.removeItem(at: file)
                return
            }
            self.descent = nil
            if let old = self.listed { try? FileManager.default.removeItem(at: old) }
            self.listed = file
            self.wholeLists += 1
            self.watchId = id
            self.kick()
        }
    }

    /// The box couldn't say its tree: its whole list, as before.
    private func treeFailed() {
        descent = nil
        treeOff = true
        HostLog.note(pair.alias, "sync", "tree compare failed · whole list")
        if started, connection.isOnline { watch() }
    }

    /// The box's list from a compare: the files of the folders it listed, and the agreed files of
    /// those that matched (a folder neither listed nor matched is gone on the box).
    nonisolated static func treeList(manifest: SyncManifest, listed: [String: SyncFolders.Listing], equal: Set<String>, into file: URL) {
        let writer = SyncLines.Writer(file)
        for (folder, listing) in listed {
            for (name, stat) in listing.files { writer.write(folder.isEmpty ? name : folder + "/" + name, stat) }
        }
        let reader = SyncLines.Reader(manifest.url)
        while let (path, stat) = reader.next() {
            if agreedStands(path, listed: listed, equal: equal) { writer.write(path, stat) }
        }
        writer.close()
    }

    /// An agreed file is the box's too when the first folder above it the box didn't list matched.
    nonisolated static func agreedStands(_ path: String, listed: [String: SyncFolders.Listing], equal: Set<String>) -> Bool {
        if equal.contains("") { return true }
        guard listed[""] != nil else { return false }
        let parent = SyncFolders.parent(path).folder
        var at = ""
        for part in parent.split(separator: "/", omittingEmptySubsequences: false) where !parent.isEmpty {
            at = at.isEmpty ? String(part) : at + "/" + part
            if listed[at] == nil { return equal.contains(at) }
        }
        return false
    }

    private func finished() {
        running = false
        rounds += 1
        onRound?()
        kick()
    }

    // MARK: Deciding

    nonisolated package enum Act: Equatable, Sendable { case agree, push, pull, deleteMac, deleteBox, both }

    /// What to do with a path: `mac` and `box` as they are, `agreed` as they last agreed.
    /// `seed`: a fresh box copy, made the Mac's exactly.
    nonisolated package static func decide(mac: SyncStat?, box: SyncStat?, agreed: SyncStat?, seed: Bool = false) -> Act {
        if SyncStat.same(mac, box) { return .agree }
        if seed { return mac != nil ? .push : .deleteBox }
        if SyncStat.same(mac, agreed) { return box != nil ? .pull : .deleteMac }
        if SyncStat.same(box, agreed) { return mac != nil ? .push : .deleteBox }
        if mac == nil { return .pull }
        if box == nil { return .push }
        return .both
    }

    // MARK: Rounds

    /// The whole lists, compared as three sorted streams (the Mac's, the box's, the agreed), off
    /// the main thread at low priority: on opening and after the link was down (tests: called
    /// with a list of their own).
    func whole(_ boxFile: URL) async {
        defer { try? FileManager.default.removeItem(at: boxFile) }
        guard tree.rootExists else {
            notice = "Sync paused · \(shownMac) is missing on this Mac"
            return
        }
        let seed = pair.fresh == true && !manifest.exists
        if seed {
            // Seed mode lasts one listing: a retry after a failed first round treats the box's
            // files as its own (new ones come here, conflicts keep both).
            var settled = pair
            settled.fresh = nil
            SyncPairs.save(settled, defaults)
        }
        tree.forgetAll()
        let work = SyncRound(tree: tree, manifest: manifest, scratch: scratch, alias: pair.alias, caseless: caseless, hashes: hashes)
        let plan = await Task.detached(priority: .utility) { work.whole(boxFile: boxFile, seed: seed) }.value
        defer { try? FileManager.default.removeItem(at: plan.agreedFile) }
        guard started, allowed(plan, whole: true), await carry(plan, low: true) else { return }
        manifest.replace(with: plan.agreedFile)
    }

    /// The changes since the last round: each changed path against its agreed state, the other
    /// side taken as agreed unless it said otherwise.
    private func changes(mac: Set<String>, box boxSide: [String: SyncStat?]) async {
        let work = SyncRound(tree: tree, manifest: manifest, scratch: scratch, alias: pair.alias, caseless: caseless, hashes: hashes)
        let plan = await Task.detached(priority: .utility) { work.changes(mac: mac, box: boxSide) }.value
        guard started, allowed(plan, whole: false), await carry(plan, low: false) else { return }
        let manifest = manifest, updates = plan.updates
        await Task.detached(priority: .utility) { manifest.apply(updates) }.value
    }

    /// Whether a round may go ahead: never on an empty side, never a bulk delete without the
    /// user's OK.
    private func allowed(_ plan: SyncPlan, whole: Bool) -> Bool {
        if plan.skippedLinks { notice = "Skipped a path through a link" }
        if let clash = plan.clash { notice = "Can't sync \(clash) to a Mac that ignores case" }
        if whole, plan.agreedBefore > 0 {
            if plan.boxFiles == 0 {
                notice = "Sync paused · \(shownBox) is empty on \(NodeNames.name(pair.alias))"
                return false
            }
            if plan.macFiles == 0 {
                notice = "Sync paused · \(shownMac) is empty on this Mac"
                return false
            }
        }
        let deletes = max(plan.deleteMac.count, plan.deleteBox.count)
        if !deletesAllowed, deletes >= Self.bulk, deletes * 2 > plan.agreedBefore {
            let side = plan.deleteMac.count >= plan.deleteBox.count ? "this Mac" : pair.alias
            askDeletes = deletes
            notice = "Sync paused · \(deletes.formatted()) files would be deleted on \(side)"
            return false
        }
        deletesAllowed = false
        return true
    }

    /// Deletes from this many files on ask first, when they're over half of what was agreed.
    package static let bulk = 10

    /// Moves the files a round decided on: case-only renames on the Mac first, then the box's
    /// copies of files changed on both, pulls, deletes, pushes. False when something failed (the
    /// agreed list stays as it was).
    private func carry(_ plan: SyncPlan, low: Bool) async -> Bool {
        // Nothing to copy over: said plainly, and the next link up looks again (never a retry loop).
        if let why = box.noWay {
            notice = "Sync paused · " + why
            try? FileManager.default.removeItem(at: plan.pushList)
            try? FileManager.default.removeItem(at: plan.pullList)
            return false
        }
        let moves = plan.pushes + plan.pulls + plan.deleteMac.count + plan.deleteBox.count + plan.renames.count > 0
        if moves { carrying = true }
        defer {
            if moves { carrying = false }
            try? FileManager.default.removeItem(at: plan.pushList)
            try? FileManager.default.removeItem(at: plan.pullList)
        }
        // Each rsync and shell of the round through the box's held connection.
        var box = self.box
        if let channel, !box.overPipe { box = await channel.box() }
        // Over the box's pipes its rsyncs go one at a time in a slot of this Mac's (`PipeSlots`):
        // past the box's two the round waits its turn, said in the row, rather than the box
        // refusing it; a stop ends the wait and the round with it.
        let slot = box.overPipe && (!plan.both.isEmpty || plan.pulls + plan.pushes > 0) ? box.alias : nil
        if let slot {
            let slots = slots
            let wait = Task { @MainActor [weak self] in
                await slots.take(slot) { ahead in self?.notice = "Sync waiting · " + PipeSlots.ahead(ahead) }
            }
            slotWait = wait
            let got = await wait.value
            if slotWait == wait { slotWait = nil }
            if notice?.hasPrefix("Sync waiting") == true { notice = nil }
            guard got, started else {
                if got { slots.give(slot) }
                return false
            }
        }
        defer { if let slot { slots.give(slot) } }
        let mac = tree.root.path + "/", remote = box.spec(pair.box + "/")
        // Its options only when something is copied: over KoreNet they make the pipe's broker,
        // which a round that moves nothing (each relink's, before 0.3.14) has no use for.
        let rsync = plan.pulls + plan.pushes > 0 || !plan.both.isEmpty ? Self.rsyncArguments(box, low: low) : []
        // rename(2): a case-only rename on a volume that ignores case.
        for (from, to) in plan.renames where tree.plain(from) && tree.plain(to) { _ = rename(tree.url(from).path, tree.url(to).path) }
        // The box's side of files changed on both: pulled by the same list form into a scratch
        // folder, then moved beside the Mac's own. No box path becomes an argument or a
        // destination of its own.
        if !plan.both.isEmpty {
            let landing = scratch.appendingPathComponent("both-\(UUID().uuidString)", isDirectory: true)
            let list = landing.appendingPathExtension("txt")
            defer {
                try? FileManager.default.removeItem(at: landing)
                try? FileManager.default.removeItem(at: list)
            }
            try? FileManager.default.createDirectory(at: landing, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: list.path, contents: Data(plan.both.map { $0.path + "\n" }.joined().utf8))
            // All of them land before any is moved: a round cut short moves none.
            let landed = await batches(list) { @MainActor [self] chunk, _ in
                ok(await runRsync(rsync + BoxLanding.rsyncSafety + ["--files-from=" + chunk.path, remote, landing.path + "/"], low))
            }
            guard landed else { return false }
            let root = tree.root
            let copies = plan.both.map(\.copy)
            for (path, copy) in plan.both where tree.plain(copy) {
                let into = tree.url(copy)
                try? FileManager.default.createDirectory(at: into.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? FileManager.default.moveItem(at: landing.appendingPathComponent(path), to: into)
            }
            // The box's copies came from it: quarantined, as a download is (`BoxLanding`).
            await FileBytes.off { BoxLanding.quarantine(pulled: copies, folders: [], under: root) }
        }
        // Lists go in batches; each one done counts, and the agreed list waits for the whole round.
        // What comes from the box makes no link out of the folder, no FIFO, socket or device, and
        // each file it brings, and each folder it makes, is quarantined (`BoxLanding`), off the
        // main actor.
        if plan.pulls > 0 {
            let root = tree.root
            let pulled = await batches(plan.pullList) { @MainActor [self] chunk, paths in
                let (names, made) = await FileBytes.off {
                    let names = BoxLanding.listed(chunk)
                    return (names, BoxLanding.missingFolders(names, under: root))
                }
                let went = ok(await runRsync(rsync + BoxLanding.rsyncSafety + ["--files-from=" + chunk.path, remote, mac], low))
                await FileBytes.off { BoxLanding.quarantine(pulled: names, folders: made, under: root) }
                guard went else { return false }
                carried += paths
                return true
            }
            guard pulled else { return false }
        }
        for path in plan.deleteMac where tree.plain(path) {
            try? FileManager.default.removeItem(at: tree.url(path))
            removeEmptyFolders(above: path)
        }
        if !plan.deleteBox.isEmpty {
            if let why = await Self.deleteOnBox(plan.deleteBox, in: pair.box, files: connection) {
                notice = "Sync paused · " + why
                return false
            }
        }
        if plan.pushes > 0 {
            let pushed = await batches(plan.pushList) { @MainActor [self] chunk, paths in
                guard ok(await runRsync(rsync + ["--files-from=" + chunk.path, mac, remote], low)) else { return false }
                carried += paths
                return true
            }
            guard pushed else { return false }
        }
        carried += plan.both.count + plan.deleteMac.count + plan.deleteBox.count + plan.renames.count
        if let first = plan.both.first {
            notice = plan.both.count == 1
                ? "Kept both: \(URL(fileURLWithPath: first.copy).lastPathComponent)"
                : "Kept both copies of \(plan.both.count) files"
        } else if notice?.hasPrefix("Sync paused") == true {
            notice = nil
        }
        return true
    }

    /// `SyncBatch.each` on a round's list; a list that can't be read or cut pauses the sync.
    private func batches(_ list: URL, _ run: @Sendable (URL, Int) async -> Bool) async -> Bool {
        do {
            return try await SyncBatch.each(list, in: scratch, size: batch, run)
        } catch {
            notice = "Sync paused · couldn't write a list (\(error.localizedDescription))"
            return false
        }
    }

    /// An rsync of a round went: 23/24 (a file went between the listing and the copy) too, the
    /// next round sees it. Else the sync pauses with one plain line (`BoxCopyWords`); rsync's
    /// own text goes to hosts.log.
    private func ok(_ output: SyncProcess.Output) -> Bool {
        guard [0, 23, 24].contains(output.status) else {
            paused(status: output.status, said: output.said)
            return false
        }
        return true
    }

    private func paused(status: Int32, said: String) {
        let why = BoxCopyWords.why(status: status, said: said)
        HostLog.note(pair.alias, "sync paused", "exit \(status): " + said)
        notice = "Sync paused · " + box.stopped(status: status, said: said)
        guard BoxCopyWords.waitsForRoute(why) else { return }
        waitingRoute = true
        routeRetryTask?.cancel()
        let wait = Self.routeRetry
        routeRetryTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.resume()
        }
    }

    /// The route may be back (it changed, or a minute went): a sync paused on an unreachable box
    /// goes again, the whole lists compared as after a drop.
    package func resume() {
        guard started, waitingRoute else { return }
        waitingRoute = false
        routeRetryTask?.cancel()
        routeRetryTask = nil
        channel?.renew()
        if connection.isOnline { watch() }
    }

    /// A round's rsync options: a stalled link ends on both sides (`--timeout` here, and on the
    /// box through `--rsync-path`) rather than hanging the sync for good. Compressed (`-z`, 0.3.13:
    /// a flaky, slow network): macOS's openrsync deflates what it sends and reads (a JSON file went
    /// over as 1/125 of its size), and the box's pipe has always allowed `-z`.
    static func rsyncArguments(_ box: SyncBox, low: Bool) -> [String] {
        ["-a", "-z", "--timeout=\(rsyncTimeout)"] + box.rsyncOptions(low, remoteTimeout: boxRsyncTimeout)
    }

    /// Seconds without I/O before the Mac's rsync gives up, and the box's.
    static let rsyncTimeout = 60
    static let boxRsyncTimeout = 120

    /// Deletes files in the box's copy (paths inside `folder`): the box does it itself
    /// (`sync.apply`, 1.12), inside its served folder; a path with a link among its folders is
    /// left alone, a folder is never deleted, and folders left empty go. Never a shell over SSH
    /// (the owner's rule: this Mac doesn't own the box): an older box, or one not linked now, says
    /// so. Nil when done, else what went wrong.
    static func deleteOnBox(_ paths: [String], in folder: String, files: any BoxFileSource) async -> String? {
        guard files.fsOps2 else { return BoxRequests.unanswered(files) }
        switch await files.syncApply(root: folder, deletes: paths, mkdirs: []) {
        case .success: return nil
        case .failure(let why): return why.message
        }
    }

    private func removeEmptyFolders(above path: String) {
        var folder = path
        while let slash = folder.lastIndex(of: "/") {
            folder = String(folder[..<slash])
            let url = tree.url(folder)
            guard ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? ["x"]).isEmpty else { return }
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// A round's decisions, made off the main thread: the lists to copy each way, the deletes, the
/// files kept twice, the Mac's case-only renames, and the agreed state after.
package final class SyncPlan: @unchecked Sendable {
    let pushList: URL
    let pullList: URL
    let push: SyncLines.Writer
    let pull: SyncLines.Writer
    package var pushes = 0, pulls = 0
    package var deleteMac: [String] = []
    package var deleteBox: [String] = []
    /// A path changed on both sides, and where the box's copy goes on the Mac.
    package var both: [(path: String, copy: String)] = []
    /// Mac names whose case the box changed: from, to.
    package var renames: [(from: String, to: String)] = []
    /// The whole round's agreed list (sorted when done); the changes round's updates.
    let agreedFile: URL
    var updates: [String: SyncStat?] = [:]
    /// What was agreed before, and what each side listed (a whole round).
    var agreedBefore = 0
    var macFiles = 0, boxFiles = 0
    package var skippedLinks = false
    /// Two box names that differ only by case ("Foo.swift and foo.swift").
    package var clash: String?

    init(scratch: URL) {
        let id = UUID().uuidString
        pushList = scratch.appendingPathComponent("push-\(id).txt")
        pullList = scratch.appendingPathComponent("pull-\(id).txt")
        agreedFile = scratch.appendingPathComponent("agreed-\(id).tsv")
        push = SyncLines.Writer(pushList)
        pull = SyncLines.Writer(pullList)
    }
}

/// One round's work, off the main thread.
package struct SyncRound: Sendable {
    let tree: SyncTree
    let manifest: SyncManifest
    let scratch: URL
    let alias: String
    let caseless: Bool
    let hashes: SyncHashCache

    package init(tree: SyncTree, manifest: SyncManifest, scratch: URL, alias: String, caseless: Bool, hashes: SyncHashCache = SyncHashCache()) {
        self.tree = tree
        self.manifest = manifest
        self.scratch = scratch
        self.alias = alias
        self.caseless = caseless
        self.hashes = hashes
    }

    /// 0.3.14: the Mac's file with its content hash, read only when its time moved against a side
    /// that has one of the same size (a file touched but not changed is then the same).
    func hashed(_ path: String, _ mac: SyncStat?, against others: [SyncStat?]) -> SyncStat? {
        guard let mac, mac.hash == nil else { return mac }
        let worth = others.contains { other in other.map { $0.hash != nil && $0.size == mac.size && $0.mtime != mac.mtime } ?? false }
        return worth ? hashes.stat(tree, path) ?? mac : mac
    }

    /// What's agreed for a file both have: the Mac's, with the box's hash when they're the same
    /// by size and time and only the box's was read.
    static func merged(_ mac: SyncStat?, _ box: SyncStat?) -> SyncStat? {
        guard var mac, mac.hash == nil, let box, box.hash != nil, box.size == mac.size, box.mtime == mac.mtime else { return mac }
        mac.hash = box.hash
        return mac
    }

    /// A name as a case-insensitive Mac volume compares it.
    func fold(_ path: String) -> String {
        caseless ? path.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil) : path
    }

    package func whole(boxFile: URL, seed: Bool) -> SyncPlan {
        let plan = SyncPlan(scratch: scratch)
        let macFile = scratch.appendingPathComponent("mac-\(UUID().uuidString).tsv")
        defer { try? FileManager.default.removeItem(at: macFile) }
        let writer = SyncLines.Writer(macFile)
        tree.each { path, stat in
            guard SyncPath.valid(path) else { return }
            writer.write(path, stat)
            plan.macFiles += 1
        }
        writer.close()
        SyncLines.sortNow(macFile)
        SyncLines.sortNow(boxFile)
        // The box's names that fold together on this Mac: neither is synced.
        var folds: [String: String] = [:]
        var clashing: Set<String> = []
        let scan = SyncLines.Reader(boxFile)
        while let (path, _) = scan.next() {
            plan.boxFiles += 1
            guard caseless else { continue }
            let folded = fold(path)
            if let other = folds[folded], other != path {
                clashing.insert(folded)
                if plan.clash == nil { plan.clash = "\(other) and \(path)" }
            } else {
                folds[folded] = path
            }
        }
        let agreed = SyncLines.Writer(plan.agreedFile)
        var taken: Set<String> = []
        var pulled: [String: String] = [:]
        let macs = SyncLines.Reader(macFile), boxes = SyncLines.Reader(boxFile), olds = SyncLines.Reader(manifest.url)
        var m = macs.next(), b = boxes.next(), o = olds.next()
        while m != nil || b != nil || o != nil {
            // The least path of the three, and each stream's entry for it.
            var path: String?
            for candidate in [m?.0, b?.0, o?.0].compactMap({ $0 }) where path.map({ SyncLines.before(candidate, $0) }) ?? true { path = candidate }
            guard let path else { break }
            let macListed = m.flatMap { SyncLines.same($0.0, path) ? $0.1 : nil }
            let boxStat = b.flatMap { SyncLines.same($0.0, path) ? $0.1 : nil }
            let old = o.flatMap { SyncLines.same($0.0, path) ? $0.1 : nil }
            if macListed != nil { m = macs.next() }
            if boxStat != nil { b = boxes.next() }
            if old != nil {
                o = olds.next()
                plan.agreedBefore += 1
            }
            // A carry's landing (an older box lists it) leaves the sync: nothing is carried or
            // deleted, its agreed state dropped.
            if SyncPath.inLanding(path) { continue }
            // A path through a link on this Mac, or one of two box names that fold together, is
            // left alone, its agreed state kept.
            guard tree.plain(path), !clashing.contains(fold(path)) else {
                if let old { agreed.write(path, old) }
                if !tree.plain(path) { plan.skippedLinks = true }
                continue
            }
            let mac = hashed(path, macListed, against: [old, boxStat])
            let act = HostSync.decide(mac: mac, box: boxStat, agreed: old, seed: seed)
            if act == .pull { pulled[fold(path)] = path }
            for (p, stat) in take(act, path, mac: mac, box: boxStat, into: plan, taken: &taken) {
                if let stat { agreed.write(p, stat) }
            }
        }
        caseRenames(plan, pulled: pulled)
        agreed.close()
        SyncLines.sortNow(plan.agreedFile)
        plan.push.close()
        plan.pull.close()
        return plan
    }

    package func changes(mac: Set<String>, box boxSide: [String: SyncStat?]) -> SyncPlan {
        let plan = SyncPlan(scratch: scratch)
        defer {
            plan.push.close()
            plan.pull.close()
        }
        let macTouched = mac.filter { SyncPath.valid($0) && !tree.ignored($0) }
        let touched = macTouched.union(boxSide.keys)
        var paths = Set<String>()
        for path in macTouched {
            paths.insert(path)
            paths.formUnion(tree.list(at: path).keys)
        }
        for (path, stat) in boxSide where stat != nil { paths.insert(path) }
        let (agreed, count) = manifest.lookup(touched)
        plan.agreedBefore = count
        paths.formUnion(agreed.keys)
        func boxNow(_ path: String) -> SyncStat? {
            if let said = boxSide[path] { return said }
            // Under a folder the box said is gone.
            var folder = path
            while let slash = folder.lastIndex(of: "/") {
                folder = String(folder[..<slash])
                if let said = boxSide[folder], said == nil { return nil }
            }
            return agreed[path]
        }
        var taken: Set<String> = []
        var pulled: [String: String] = [:]
        for path in paths.sorted(by: SyncLines.before) where SyncPath.valid(path) && !SyncPath.inLanding(path) {
            guard tree.plain(path) else {
                plan.skippedLinks = true
                continue
            }
            let boxStat = boxNow(path)
            let macNow = hashed(path, tree.stat(path), against: [agreed[path], boxStat])
            let act = HostSync.decide(mac: macNow, box: boxStat, agreed: agreed[path])
            if act == .agree, SyncStat.same(macNow, agreed[path]) {
                // The same file (touched, not changed): nothing moves; the agreed list learns its
                // time or hash.
                if let now = Self.merged(macNow, boxStat), now != agreed[path] { plan.updates[path] = .some(now) }
                continue
            }
            if act == .pull { pulled[fold(path)] = path }
            for (p, stat) in take(act, path, mac: macNow, box: boxStat, into: plan, taken: &taken) { plan.updates[p] = .some(stat) }
        }
        caseRenames(plan, pulled: pulled)
        return plan
    }

    /// On a Mac that ignores case, a delete of a name whose other-case twin is pulled in the same
    /// round is the box renaming it: the Mac renames its file instead of deleting it.
    private func caseRenames(_ plan: SyncPlan, pulled: [String: String]) {
        guard caseless, !pulled.isEmpty else { return }
        plan.deleteMac.removeAll { path in
            guard let to = pulled[fold(path)], to != path else { return false }
            plan.renames.append((path, to))
            return true
        }
    }

    /// Records a decision; the path's agreed state after the round, if any. A path one side left
    /// out because the folder's rules ignore it is never deleted on the other: it leaves the sync.
    private func take(_ act: HostSync.Act, _ path: String, mac: SyncStat?, box: SyncStat?, into plan: SyncPlan, taken: inout Set<String>) -> [(String, SyncStat?)] {
        switch act {
        case .agree:
            return [(path, Self.merged(mac, box))]
        case .push:
            plan.push.raw(path + "\n")
            plan.pushes += 1
            // Its hash read here (it goes as it is), so the box's tree and the agreed one match.
            return [(path, mac.flatMap { $0.hash == nil ? hashes.stat(tree, path) ?? $0 : $0 })]
        case .pull:
            // A file this Mac's rules leave out (an older box lists noisy files) never comes here.
            if tree.ignored(path) { return [] }
            plan.pull.raw(path + "\n")
            plan.pulls += 1
            return [(path, box)]
        case .deleteMac:
            if !tree.ignored(path) { plan.deleteMac.append(path) }
            return [(path, nil)]
        case .deleteBox:
            if !tree.ignored(path) { plan.deleteBox.append(path) }
            return [(path, nil)]
        case .both:
            let copy = conflictName(path, taken: &taken)
            plan.both.append((path, copy))
            plan.push.raw(path + "\n" + copy + "\n")
            plan.pushes += 2
            return [(path, mac), (copy, box)]
        }
    }

    /// `notes (mybox).md` beside `notes.md`, numbered when that's taken too.
    private func conflictName(_ path: String, taken: inout Set<String>) -> String {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        let dot = name.lastIndex(of: ".").flatMap { $0 == name.startIndex ? nil : $0 }
        let stem = dot.map { String(name[..<$0]) } ?? name
        let ext = dot.map { String(name[$0...]) } ?? ""
        let folder = path.contains("/") ? String(path[..<path.lastIndex(of: "/")!]) + "/" : ""
        var n = 1
        while true {
            let mark = n == 1 ? NodeNames.name(alias) : "\(NodeNames.name(alias)) \(n)"
            let name = folder + "\(stem) (\(mark))\(ext)"
            if !taken.contains(fold(name)), tree.stat(name) == nil, !FileManager.default.fileExists(atPath: tree.url(name).path) {
                taken.insert(fold(name))
                return name
            }
            n += 1
        }
    }
}

// MARK: - Pairing

extension HostSync {
    /// Which way a new pair's first round goes. No agreed list yet, so that round is a merge: a
    /// file on one side only goes to the other, one on both that differs is kept twice.
    package enum Start: Equatable, Sendable {
        /// The box folder is empty: the Mac's files go there.
        case toBox
        /// The Mac folder is empty: the box's come here.
        case toMac
        /// Both have files.
        case merge
    }

    /// Whether a pair may be made, and the one question first when it's big or both have files.
    package enum Check: Equatable, Sendable {
        case go(Start)
        case ask(String, Start)
        case refuse(String)
    }

    /// Asked about above this.
    package static let askBytes: Int64 = 1 << 30
    static let askFiles = 20_000

    package static let mergeQuestion = "Both have files · Merge (keeps both on conflicts)"

    /// `.<name>.kore-<8 hex>` as a find(1) pattern's tail.
    private static let landingHex = String(repeating: "[0-9a-fA-F]", count: 8)

    /// Script for the box: the folder's carried files (as SyncTree skips them, less .gitignore,
    /// carries' landings too), its size and the room left there, or `missing`.
    static let boxCountScript = """
        [ -d "$1" ] || { echo missing; exit 0; }
        n=$(find "$1" \\( -name .git -o -name .build -o -name node_modules -o -name '.kore-copy-*' -o -name '.*.kore-\(landingHex)' \\) -prune -o -type f ! -name .DS_Store -print 2>/dev/null | wc -l)
        k=$(du -sk "$1" 2>/dev/null | cut -f1)
        f=$(df -Pk "$1" | tail -1 | awk '{print $4}')
        echo "$n ${k:-0} ${f:-0}"
        """

    /// The box folder's files, bytes and room: `fs.stat` on a 1.12 box, else `boxCountScript`.
    /// Nil when it's missing.
    package static func boxSide(_ path: String, via box: SyncBox, link: (any BoxFileSource)?) async -> Result<BoxStat?, HostRefusal> {
        if let link, link.fsOps2 { return await link.stat(path) }
        let said = await box.shell(boxCountScript, [path])
        let words = said.out.split(whereSeparator: \.isWhitespace)
        if words.first == "missing" { return .success(nil) }
        guard said.status == 0, words.count == 3, let files = Int(words[0]), let kb = Int64(words[1]), let freeKB = Int64(words[2]) else {
            return .failure(HostRefusal(message: said.said))
        }
        return .success(BoxStat(files: files, bytes: kb * 1024, free: freeKB * 1024))
    }

    /// The Mac folder's carried files and bytes.
    static func count(_ mac: URL) async -> (files: Int, bytes: Int64) {
        await Task.detached(priority: .userInitiated) {
            var files = 0, bytes: Int64 = 0
            SyncTree(root: mac).each { _, stat in
                files += 1
                bytes += stat.size
            }
            return (files, bytes)
        }.value
    }

    /// Looks at both folders: which way the first round goes, whether each side has the room, and
    /// the one question when it's big (over `askBytes` or `askFiles`) or both have files.
    /// `link`: the box's link; a 1.12 box says its side itself (`fs.stat`), an older one by a
    /// shell over SSH.
    package static func check(
        mac: URL, alias: String, box path: String, via box: SyncBox, link: (any BoxFileSource)? = nil, pairs: [SyncPair]
    ) async -> Check {
        if let why = SyncPairs.refusal(mac: mac, alias: alias, box: path, in: pairs) { return .refuse(why) }
        guard SyncTree(root: mac).rootExists else { return .refuse("\(SyncPairs.shown(mac: mac.path)) isn't a folder on this Mac") }
        let boxFiles: Int, boxBytes: Int64, boxFree: Int64
        switch await boxSide(path, via: box, link: link) {
        case .failure(let why): return .refuse("Can't reach \(NodeNames.name(alias)): " + why.message)
        case .success(nil): return .refuse("\(SyncPairs.shown(box: path)) is missing on \(NodeNames.name(alias))")
        case .success(let stat?): (boxFiles, boxBytes, boxFree) = (stat.files, stat.bytes, stat.free)
        }
        let (macFiles, macBytes) = await count(mac)
        let macFree = (try? mac.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        func big(_ files: Int, _ bytes: Int64) -> Bool { bytes > askBytes || files > askFiles }
        func amount(_ files: Int, _ bytes: Int64) -> String { "\(size(bytes)) · \(files >= 1000 ? "\(files / 1000)k" : "\(files)") files" }
        // What goes to the box must fit there, what comes here must fit here, a tenth to spare.
        if macFiles > 0, boxFree > 0, macBytes + macBytes / 10 > boxFree {
            return .refuse("Needs \(size(macBytes)) · \(NodeNames.name(alias)) has \(size(boxFree)) free")
        }
        if boxFiles > 0, let macFree, macFree > 0, boxBytes + boxBytes / 10 > macFree {
            return .refuse("Needs \(size(boxBytes)) · this Mac has \(size(macFree)) free")
        }
        switch (macFiles > 0, boxFiles > 0) {
        case (true, true): return .ask(mergeQuestion, .merge)
        case (false, true): return big(boxFiles, boxBytes) ? .ask("\(amount(boxFiles, boxBytes)) · Copy to this Mac", .toMac) : .go(.toMac)
        default: return big(macFiles, macBytes) ? .ask("\(amount(macFiles, macBytes)) · Copy to \(NodeNames.name(alias))", .toBox) : .go(.toBox)
        }
    }

    /// Keeps the pair; its first round runs once its box window is open. Anything a past pair of
    /// these two folders agreed on is forgotten, so that round only adds and keeps both.
    @discardableResult
    package static func pair(mac: URL, alias: String, box: String, root: URL = HostCache.root(), defaults: UserDefaults = .standard) -> SyncPair {
        let pair = SyncPair(mac: mac.standardizedFileURL.path, alias: alias, box: box)
        forget(pair, root: root)
        SyncPairs.save(pair, defaults)
        return pair
    }

    /// Stop syncing: the pair and what it agreed on go; no file on either side is touched.
    package static func unpair(alias: String, box: String, root: URL = HostCache.root(), defaults: UserDefaults = .standard) {
        guard let pair = SyncPairs.pair(alias: alias, box: box, defaults) else { return }
        live[pair.mac]?.stop()
        SyncPairs.remove(alias: alias, box: box, defaults)
        forget(pair, root: root)
    }

    /// A forgotten box's pairs (`BoxForget`, by every key it went by): each sync stops, the
    /// pairs and what they agreed on go; no file on either side is touched. Pairing the same two
    /// folders again starts as a first pair (both have files: the merge question).
    package static func drop(boxes keys: Set<String>, root: URL = HostCache.root(), defaults: UserDefaults = .standard) {
        let gone = SyncPairs.all(defaults).filter { keys.contains($0.alias) }
        guard !gone.isEmpty else { return }
        for pair in gone {
            live[pair.mac]?.stop()
            live[pair.mac] = nil
            forget(pair, root: root)
        }
        defaults.set(try? JSONEncoder().encode(SyncPairs.all(defaults).filter { !keys.contains($0.alias) }), forKey: SyncPairs.key)
        SyncPairList.shared.reload()
    }

    private static func forget(_ pair: SyncPair, root: URL) {
        let files = files(pair, root: root)
        try? FileManager.default.removeItem(at: files.manifest)
        try? FileManager.default.removeItem(at: files.scratch)
    }
}

// MARK: - For the UI

/// The pairs as the box windows show them, read again after each change made here, and the syncs
/// running now with whether each is carrying files.
@MainActor @Observable
package final class SyncPairList {
    package static let shared = SyncPairList()

    package private(set) var pairs: [SyncPair]
    /// The syncs running, by Mac folder.
    package internal(set) var live: [String: HostSync] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let root: URL

    package init(defaults: UserDefaults = .standard, root: URL = HostCache.root()) {
        self.defaults = defaults
        self.root = root
        pairs = SyncPairs.all(defaults)
    }

    package func reload() {
        let now = SyncPairs.all(defaults)
        if now != pairs { pairs = now }
        if keeping { keep() } else { followMirrors() }
    }

    // MARK: Syncs, shared and kept

    /// How many holders each running sync has: its windows, and the keeper.
    @ObservationIgnored private var holders: [ObjectIdentifier: Int] = [:]
    /// The pairs kept syncing with no window, their syncs and the link held for each, by Mac folder.
    @ObservationIgnored private var kept: [String: (pair: SyncPair, sync: HostSync, connection: HostConnection)] = [:]
    @ObservationIgnored private var keeping = false
    /// The pairs kept syncing now, by Mac folder (tests).
    var keptPairs: Set<String> { Set(kept.keys) }
    /// A pair's sync on its box's link (tests: their own box and link).
    @ObservationIgnored package var makeSync: @MainActor (SyncPair, HostConnection) -> HostSync? = { pair, connection in
        HostSync(pair: pair, connection: connection)
    }
    /// The link a kept pair holds (tests: their own).
    @ObservationIgnored package var link: @MainActor (String) -> HostConnection = { HostConnection.named($0) }

    /// The pair's sync, held once more: the one running (a window and the keeper share it), else
    /// a new one started. `relinquish` once per call.
    package func acquire(_ pair: SyncPair, connection: HostConnection) -> HostSync? {
        if let running = HostSync.live[pair.mac], running.pair.sameFolders(pair), running.isRunning {
            holders[ObjectIdentifier(running), default: 0] += 1
            return running
        }
        guard let sync = makeSync(pair, connection) else { return nil }
        sync.start()
        holders[ObjectIdentifier(sync)] = 1
        followMirrors()
        return sync
    }

    /// Held once less: with its last holder the sync stops.
    package func relinquish(_ sync: HostSync) {
        let id = ObjectIdentifier(sync)
        let left = max(0, (holders[id] ?? 0) - 1)
        holders[id] = left == 0 ? nil : left
        if left == 0 {
            sync.stop()
            followMirrors()
        }
    }

    /// From launch on: pairs that keep syncing run with no window, each holding its box's link;
    /// a pair unpaired, forgotten or turned off stops (`keep` after each change).
    package func startKeeping() {
        keeping = true
        keep()
    }

    /// The kept syncs follow the pairs.
    package func keep() {
        let wanted = keeping ? Dictionary(pairs.filter(\.keepsSyncing).map { ($0.mac, $0) }, uniquingKeysWith: { _, b in b }) : [:]
        for (mac, held) in kept where !(wanted[mac]?.sameFolders(held.pair) ?? false) || !held.sync.isRunning {
            kept[mac] = nil
            relinquish(held.sync)
            held.connection.release(.keep)
        }
        for (mac, pair) in wanted where kept[mac] == nil {
            let connection = link(pair.alias)
            guard !connection.forgotten else { continue }
            // Kept with no window: its link isn't redialled on a timer; a run that needs the box
            // dials it (`need`).
            connection.retain(.keep)
            guard let sync = acquire(pair, connection: connection) else {
                connection.release(.keep)
                continue
            }
            kept[mac] = (pair, sync, connection)
        }
        followMirrors()
    }

    // MARK: Files + chats

    /// Each chat's own "Sync this chat", by `alias/chatId`: what it says over the folder's level.
    static let chatsKey = "syncChats"
    /// The mirrors of each running level-2 pair, by Mac folder.
    @ObservationIgnored private var mirrors: [String: ChatMirrorBatches] = [:]
    /// A mirror took a batch: its Mac folder and the chat (the windows show it).
    @ObservationIgnored package var onMirrorBatch: (@MainActor (String, String) -> Void)?
    /// Bumped as levels and chats' toggles change (the menus read it).
    package private(set) var chatToggles = 0

    private func toggles() -> [String: Bool] { defaults.dictionary(forKey: Self.chatsKey) as? [String: Bool] ?? [:] }

    /// Whether a box chat in a pair syncs: its own toggle, else the folder's level.
    package func syncs(_ pair: SyncPair, chatId: String) -> Bool {
        _ = chatToggles
        return toggles()[pair.alias + "/" + chatId] ?? pair.syncsChats
    }

    /// "Sync this chat" on or off.
    package func setSyncs(_ on: Bool, pair: SyncPair, chatId: String) {
        var all = toggles()
        all[pair.alias + "/" + chatId] = on
        defaults.set(all, forKey: Self.chatsKey)
        chatToggles &+= 1
        mirrors[pair.mac]?.refresh()
    }

    /// The folder's level: Files, or Files + chats. It sets the default for new chats only: the
    /// chats there now keep what they had.
    package func setSyncsChats(_ on: Bool, mac: String) {
        guard var pair = pairs.first(where: { $0.mac == mac }), pair.syncsChats != on else { return }
        var all = toggles()
        for meta in link(pair.alias).chats(in: pair.box) where all[pair.alias + "/" + meta.id] == nil {
            all[pair.alias + "/" + meta.id] = pair.syncsChats
        }
        defaults.set(all, forKey: Self.chatsKey)
        pair.chats = on ? true : nil
        SyncPairs.save(pair, defaults)
        chatToggles &+= 1
        reload()
        followMirrors()
    }

    /// A level-2 pair's mirrors, while its sync runs.
    package func mirrors(mac: String) -> ChatMirrorBatches? { mirrors[mac] }

    /// Mirrors run for each running sync of a level-2 pair, and stop with it.
    func followMirrors() {
        for (mac, mirror) in mirrors {
            let pair = pairs.first { $0.mac == mac }
            if pair?.syncsChats != true || HostSync.live[mac]?.isRunning != true || pair.map({ HostSync.live[mac]?.pair.sameFolders($0) != true }) ?? true {
                mirror.stop()
                mirrors[mac] = nil
            }
        }
        for pair in pairs where pair.syncsChats && mirrors[pair.mac] == nil {
            guard let sync = HostSync.live[pair.mac], sync.isRunning, sync.pair.sameFolders(pair) else { continue }
            let mirror = ChatMirrorBatches(link: sync.link, folder: pair.box) { [weak self] id in self?.syncs(pair, chatId: id) ?? false }
            mirrors[pair.mac] = mirror
            let mac = pair.mac
            mirror.onBatch = { [weak self] id in
                self?.chatToggles &+= 1
                self?.onMirrorBatch?(mac, id)
            }
            mirror.start()
        }
    }

    /// Turns a pair's syncing with no window on or off.
    package func setKeepsSyncing(_ on: Bool, mac: String) {
        guard var pair = pairs.first(where: { $0.mac == mac }) else { return }
        pair.background = on ? nil : false
        SyncPairs.save(pair, defaults)
        reload()
    }

    package func pair(alias: String, box: String) -> SyncPair? { pairs.first { SyncPairs.sameBox($0.alias, alias) && $0.box == box } }

    /// The synced box folder this one is inside.
    package func around(alias: String, box: String) -> SyncPair? { SyncPairs.around(alias: alias, box: box, in: pairs) }

    package func refusal(mac: URL, alias: String, box: String) -> String? { SyncPairs.refusal(mac: mac, alias: alias, box: box, in: pairs) }

    /// The pair in the way of that one, for "Unpair that first".
    package func blocker(mac: URL, alias: String, box: String) -> SyncPair? { SyncPairs.blocker(mac: mac, alias: alias, box: box, in: pairs) }

    package func check(mac: URL, alias: String, box: String, via sync: SyncBox, link: (any BoxFileSource)? = nil) async -> HostSync.Check {
        await HostSync.check(mac: mac, alias: alias, box: box, via: sync, link: link, pairs: pairs)
    }

    package func pair(mac: URL, alias: String, box: String) {
        HostSync.pair(mac: mac, alias: alias, box: box, root: root, defaults: defaults)
        reload()
    }

    package func unpair(alias: String, box: String) {
        HostSync.unpair(alias: alias, box: box, root: root, defaults: defaults)
        reload()
    }
}
