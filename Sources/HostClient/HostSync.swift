import Foundation
import KoreCore
import LinkProtocol
import Observation

package struct SyncPair: Codable, Equatable, Hashable, Sendable {
    package var mac: String
    package var alias: String
    package var box: String
    package var fresh: Bool?
    package var background: Bool?
    package var chats: Bool?

    package init(mac: String, alias: String, box: String, fresh: Bool? = nil, background: Bool? = nil, chats: Bool? = nil) {
        self.mac = mac
        self.alias = alias
        self.box = box
        self.fresh = fresh
        self.background = background
        self.chats = chats
    }

    package var syncsChats: Bool { chats == true }

    package var keepsSyncing: Bool { background != false }

    package func sameFolders(_ other: SyncPair) -> Bool { mac == other.mac && alias == other.alias && box == other.box }
}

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

    package static func save(_ pair: SyncPair, _ defaults: UserDefaults = .standard) {
        let pairs = all(defaults).filter { $0.mac != pair.mac && !(sameBox($0.alias, pair.alias) && $0.box == pair.box) } + [pair]
        defaults.set(try? JSONEncoder().encode(pairs), forKey: key)
    }

    package static func remove(alias: String, box: String, _ defaults: UserDefaults = .standard) {
        let pairs = all(defaults).filter { !(sameBox($0.alias, alias) && $0.box == box) }
        defaults.set(try? JSONEncoder().encode(pairs), forKey: key)
    }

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

    package static func within(_ path: String, _ folder: String) -> Bool {
        let path = trimmed(path), folder = trimmed(folder)
        return path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    private static func trimmed(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    package static func around(alias: String, box: String, in pairs: [SyncPair]) -> SyncPair? {
        pairs.first { sameBox($0.alias, alias) && $0.box != box && within(box, $0.box) }
    }

    package static func refusal(mac: URL, alias: String, box: String, in pairs: [SyncPair]) -> String? {
        refused(mac: mac, alias: alias, box: box, in: pairs)?.line
    }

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

    package static func shown(mac: String) -> String { (mac as NSString).abbreviatingWithTildeInPath }

    package static func shown(box: String) -> String {
        if box.hasPrefix("/root/") { return "~/" + box.dropFirst("/root/".count) }
        guard box.hasPrefix("/home/") else { return box }
        let parts = box.dropFirst("/home/".count).split(separator: "/", maxSplits: 1)
        return parts.count == 2 ? "~/" + parts[1] : box
    }
}

// The box's shell parses rsync remote paths too: every path and name must go through ShellQuote.single.
package struct SyncBox: Sendable {
    package let alias: String
    package let base: String?
    private let routed: Bool
    private let program: [String]
    private let extra: [String]
    package var pipe: PipeLink?

    package struct PipeLink: Sendable {
        package var usable: @MainActor @Sendable () -> Bool
        package var eCommand: @MainActor @Sendable () -> String?
        package var noWay: @MainActor @Sendable () -> String?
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

    package static func ssh(_ alias: String, program: String = SSHTransport.ssh) -> SyncBox? {
        guard validAlias(alias), BoxAddress(alias) != nil else { return nil }
        return SyncBox(alias: alias, base: nil, routed: true, program: [program] + sshOptions, extra: [])
    }

    @MainActor package static func box(_ connection: HostConnection) -> SyncBox? {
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

    @MainActor package var noWay: String? { pipe?.noWay() }

    @MainActor package func stopped(status: Int32, said: String) -> String {
        if let needs = pipe?.needs() { return needs }
        return BoxCopyWords.line(why(status: status, said: said), box: NodeNames.name(alias))
    }

    @MainActor package func why(status: Int32, said: String) -> BoxCopyWords.Why {
        BoxCopyWords.why(status: status, said: said, overPipe: overPipe)
    }

    @MainActor package var overPipe: Bool { pipe?.usable() ?? false }

    var ssh: [String] {
        (routed ? BoxSSH.head(alias, program: program[0], options: Array(program.dropFirst())) : program) + extra
    }

    var host: String { BoxSSH.host(alias) }

    package static func via(_ program: String, alias: String, base: String?) -> SyncBox {
        SyncBox(alias: alias, base: base, routed: false, program: [program], extra: [])
    }

    package static func validAlias(_ alias: String) -> Bool { BoxAddress.valid(alias) }

    package func spec(_ path: String) -> String { host + ":" + ShellQuote.single(path) }

    @MainActor package func rsyncOptions(_ low: Bool, remoteTimeout: Int? = nil) -> [String] {
        if let pipe, pipe.usable() { return ["-e", pipe.eCommand() ?? "/usr/bin/false"] }
        if pipe?.needs() != nil { return ["-e", "/usr/bin/false"] }
        return ["-e", sshCommand] + (remoteTimeout.map { ["--rsync-path=rsync --timeout=\($0)"] } ?? [])
    }

    var sshCommand: String {
        (ssh + ["--"]).map { $0.contains(where: { " '\"\\".contains($0) }) ? ShellQuote.single($0) : $0 }.joined(separator: " ")
    }

    var channelKey: String { (program + extra + ["--", host]).joined(separator: "\u{0}") }

    func through(socket: String) -> SyncBox {
        var box = SyncBox(alias: alias, base: base, routed: routed, program: program, extra: extra + ["-o", "ControlMaster=no", "-o", "ControlPath=" + socket])
        box.pipe = pipe
        return box
    }

    func masterArgv(socket: String) -> [String] {
        ssh + ["-M", "-o", "ControlPath=" + socket, "-o", "ControlPersist=no", "--", host, "cat >/dev/null"]
    }

    package func shell(_ script: String, _ args: [String] = [], input: Data? = nil, low: Bool = false) async -> SyncProcess.Output {
        let argv = shellArgv(script, args)
        return await SyncProcess.run(argv[0], Array(argv.dropFirst()), input: input, low: low)
    }

    func shellArgv(_ script: String, _ args: [String] = []) -> [String] {
        let command = "sh -c " + ShellQuote.single(script) + " sh" + args.map { " " + ShellQuote.single($0) }.joined()
        return ssh + ["--", host, command]
    }
}

enum SyncBatch {
    package static let size = 5_000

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
        return try await send(lines + (open ? 1 : 0))
    }
}

@MainActor @Observable
package final class HostSync {
    package let pair: SyncPair
    package private(set) var notice: String?
    package private(set) var boxWatches = true
    package private(set) var askDeletes: Int?

    @ObservationIgnored private let connection: HostConnection
    package var link: HostConnection { connection }
    @ObservationIgnored private let box: SyncBox
    @ObservationIgnored private let tree: SyncTree
    @ObservationIgnored private let manifest: SyncManifest
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let scratch: URL
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let caseless: Bool
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored package private(set) var channel: SyncChannel?
    @ObservationIgnored private let channelFolder: URL
    @ObservationIgnored var heldConnection = true
    @ObservationIgnored package private(set) var gather = SyncGather()
    @ObservationIgnored private var gathering: Task<Void, Never>?
    @ObservationIgnored package var now: () -> TimeInterval = SyncClock.now
    @ObservationIgnored private var macPending: Set<String> = []
    @ObservationIgnored private var boxPending: [String: SyncStat?] = [:]
    @ObservationIgnored private var listing: SyncLines.Writer?
    @ObservationIgnored private var listed: URL?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var started = false
    @ObservationIgnored private var compared = false
    @ObservationIgnored private var roundFailed = false
    @ObservationIgnored private var partialCopy = false
    @ObservationIgnored private var partialFiles = 0
    @ObservationIgnored private var owedMac: Set<String> = []
    @ObservationIgnored private var owedBox: [String: SyncStat?] = [:]
    @ObservationIgnored private var owedWhole = false
    @ObservationIgnored private(set) var misses = 0
    @ObservationIgnored private var retrying: Task<Void, Never>?
    @ObservationIgnored var missRetry: Duration = .seconds(30)
    @ObservationIgnored private(set) var stalled: String?
    @ObservationIgnored private var resumeFrom: String?
    @ObservationIgnored private(set) var watchId: String?
    @ObservationIgnored private var counted: String?
    @ObservationIgnored private var seen = 0
    @ObservationIgnored private var everWatched = false
    @ObservationIgnored package var stableAfter: Duration = .seconds(30)
    @ObservationIgnored var sleep: nonisolated(nonsending) @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    @ObservationIgnored private var steady: Task<Void, Never>?
    @ObservationIgnored private(set) var syncBytes = 0
    @ObservationIgnored private(set) var wholeLists = 0
    @ObservationIgnored package private(set) var resumes = 0
    @ObservationIgnored private let hashes = SyncHashCache()
    @ObservationIgnored private var descent: Task<Void, Never>?
    @ObservationIgnored private var treeOff = false
    @ObservationIgnored package var trees = true
    @ObservationIgnored private(set) var treeRoots = 0
    @ObservationIgnored private(set) var treeEqual = 0
    @ObservationIgnored private(set) var treeAsks = 0
    @ObservationIgnored private(set) var treeFiles = 0
    static let treeAsk = 500
    var macHashed: Int { hashes.hashed }
    package var idle: Bool { !running && listing == nil && descent == nil && listed == nil && gathering == nil && macPending.isEmpty && boxPending.isEmpty }
    @ObservationIgnored var macHeard: (([String]) -> Void)?
    @ObservationIgnored private var deletesAllowed = false
    @ObservationIgnored package private(set) var carried = 0
    @ObservationIgnored package private(set) var rounds = 0
    @ObservationIgnored var onRound: (() -> Void)?
    @ObservationIgnored package var settle: TimeInterval = 0.3
    @ObservationIgnored var runRsync: @Sendable (_ arguments: [String], _ low: Bool) async -> SyncProcess.Output = {
        await SyncProcess.run("/usr/bin/rsync", $0, low: $1)
    }
    @ObservationIgnored private(set) var waitingRoute = false
    @ObservationIgnored private var routeRetryTask: Task<Void, Never>?
    @ObservationIgnored private var slotWait: Task<Bool, Never>?
    @ObservationIgnored package var slots: PipeSlots = .shared
    @ObservationIgnored private var routeObserver: NSObjectProtocol?
    static var routeRetry: Duration = .seconds(60)

    @ObservationIgnored var batch = SyncBatch.size

    static var live: [String: HostSync] {
        get { SyncPairList.shared.live }
        set { SyncPairList.shared.live = newValue }
    }
    package private(set) var carrying = false
    package private(set) var catchingUp = false
    package private(set) var held = false
    @ObservationIgnored private var holding: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private(set) var pace = SyncPace()
    @ObservationIgnored var chatsBehind: @MainActor () -> Bool
    @ObservationIgnored var chatsWait = 60
    @ObservationIgnored private(set) var chatsWaited = 0
    @ObservationIgnored private var copying: Task<SyncProcess.Output, Never>?
    var heldRsyncs: Int { holding.count }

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
        if let data = try? Data(contentsOf: Self.gitFile(files.manifest)), let git = try? JSONDecoder().decode(SyncGitFacts.self, from: data) { tree.use(git) }
        scratch = files.scratch
        let alias = pair.alias
        chatsBehind = { ChatMirrors.shared.behind(alias) }
    }

    @discardableResult
    package func pause() -> Bool {
        guard catchingUp else { return false }
        held = true
        copying?.cancel()
        return true
    }

    package func go() {
        held = false
        let waiting = holding
        holding = []
        for waiter in waiting { waiter.resume() }
        hurry()
    }

    private func heldBack() async { if held { await withCheckedContinuation { holding.append($0) } } }

    private func paced(_ arguments: [String], _ low: Bool) async -> SyncProcess.Output {
        while true {
            await heldBack()
            guard started else { return .stopped }
            while catchingUp, chatsWaited < chatsWait, started, !held, chatsBehind() {
                await sleep(.milliseconds(500))
                chatsWaited += 1
            }
            guard started else { return .stopped }
            if held { continue }
            let run = runRsync, limited = catchingUp, all = Array(arguments.dropLast(2)) + pace.arguments(catchingUp: limited) + Array(arguments.suffix(2))
            let copy = Task { await run(all, low) }
            copying = copy
            var output = await copy.value
            if copying == copy { copying = nil }
            guard started else { return .stopped }
            if copy.isCancelled { continue }
            pace.heard(output.out, limited: limited)
            output.out = SyncPace.withoutStats(output.out)
            return output
        }
    }

    private func caughtUp() {
        guard catchingUp, started, compared, !running, !roundFailed, listing == nil, listed == nil, descent == nil, macPending.isEmpty, boxPending.isEmpty
        else { return }
        catchingUp = false
        go()
    }

    static func files(_ pair: SyncPair, root: URL) -> (manifest: URL, scratch: URL) {
        let folder = HostCache(alias: pair.alias, root: root).folder.appendingPathComponent("sync", isDirectory: true)
        let name = HostCache.safe(StableID.of(pair.mac + "\n" + pair.box, prefix: "p_"))
        return (folder.appendingPathComponent(name + ".tsv"), folder.appendingPathComponent(name + ".work", isDirectory: true))
    }

    static func gitFile(_ manifest: URL) -> URL { manifest.deletingPathExtension().appendingPathExtension("git.json") }
    private var key: String { "sync:" + pair.mac }

    package func start() {
        guard !started else { return }
        Self.live[pair.mac]?.stop()
        Self.live[pair.mac] = self
        started = true
        catchingUp = true
        chatsWaited = 0
        try? FileManager.default.removeItem(at: scratch)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let real = realPath(pair.mac)
        let base = real.hasSuffix("/") ? real : real + "/"
        watcher = FolderWatcher(URL(fileURLWithPath: pair.mac), latency: settle) { [weak self] paths in
            guard let self else { return }
            var heard: [String] = []
            for path in paths where path.hasPrefix(base) {
                let relative = String(path.dropFirst(base.count))
                self.tree.forget(relative)
                self.macPending.insert(relative)
                heard.append(relative)
            }
            self.macHeard?(heard)
            self.gathered()
        }
        if heldConnection, !box.overPipe, box.noWay == nil { channel = SyncChannel.open(box, folder: channelFolder) }
        connection.onSync(pair.box) { [weak self] raw in self?.received(raw) }
        connection.onSnapshot(key) { [weak self] in self?.linkUp() }
        connection.onLink(key) { [weak self] up in if !up { self?.linkLost() } }
        routeObserver = NotificationCenter.default.addObserver(forName: SSHTailnetRoute.changed, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.resume() }
        }
        if connection.isOnline { watch() }
    }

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
        copying?.cancel()
        retrying?.cancel()
        (copying, retrying) = (nil, nil)
        (owedMac, owedBox, owedWhole, misses, stalled) = ([], [:], false, 0, nil)
        catchingUp = false
        go()
    }

    package var unsettled: Int {
        guard started else { return 1 }
        return macPending.count + boxPending.count + (running ? 1 : 0) + (listing != nil || listed != nil ? 1 : 0)
            + (descent != nil || !compared || roundFailed ? 1 : 0)
    }

    private func gathered() {
        guard started, gathering == nil else { return }
        let wait = gather.delay(at: now() - gather.quiet) - gather.quiet
        guard wait > 0 else { return kick() }
        gathering = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.gathering = nil
            self.kick()
        }
    }

    func hurry() {
        guard gathering != nil else { return }
        gathering?.cancel()
        gathering = nil
        kick()
    }

    package func refresh() {
        guard started, !boxWatches, listing == nil, listed == nil, connection.isOnline else { return }
        watch()
    }

    package func allowDeletes() {
        guard started, askDeletes != nil else { return }
        askDeletes = nil
        deletesAllowed = true
        notice = nil
        watch()
    }

    private func linkUp() {
        waitingRoute = false
        channel?.renew()
        steady?.cancel()
        steady = nil
        guard everWatched else { return watch() }
        if let id = resumeFrom { return takeUp(id) }
        listWhenSteady()
    }

    private func linkLost() {
        guard started else { return }
        catchingUp = true
        chatsWaited = 0
        steady?.cancel()
        steady = nil
        compared = false
        listing?.close()
        listing = nil
        descent?.cancel()
        descent = nil
    }

    private func takeUp(_ id: String) {
        let folder = pair.box, connection = connection, seen = counted == id ? self.seen : 0
        Task { [weak self] in
            let result = await connection.command { HostWire.syncWatch(id: $0, folder: folder, watch: id, seen: seen) }
            guard let self, self.started, connection.isOnline else { return }
            if !result.ok {
                self.resumeFrom = nil
                self.listWhenSteady()
            }
        }
    }

    private func listWhenSteady() {
        steady?.cancel()
        let wait = stableAfter, sleep = sleep
        steady = Task { [weak self] in
            await sleep(wait)
            guard !Task.isCancelled, let self, self.started, self.connection.isOnline else { return }
            self.steady = nil
            self.watch()
        }
    }

    private func watch() {
        compared = false
        everWatched = true
        resumeFrom = nil
        watchId = nil
        listing?.close()
        listing = nil
        descent?.cancel()
        descent = nil
        let tree = trees && !treeOff && connection.caps.contains(SyncTreeWire.cap)
        let folder = pair.box, connection = connection, listPace = catchingUp ? pace.limit * 1024 : nil
        Task { [weak self] in
            let result = await connection.command { HostWire.syncWatch(id: $0, folder: folder, watch: "", tree: tree, pace: listPace) }
            if !result.ok, let self, self.started {
                self.notice = result.code == .invalid ? "\(NodeNames.name(self.pair.alias)) can't sync yet · update it" : result.message ?? "Sync paused"
            }
        }
    }

    private var shownBox: String { SyncPairs.shown(box: pair.box) }

    private var shownMac: String { SyncPairs.shown(mac: pair.mac) }

    private func received(_ raw: Data) {
        guard started, let changed = HostWire.syncChanged(raw) else { return }
        syncBytes += raw.count
        if changed.resumed != true {
            if let id = changed.watch, id != counted { (counted, seen) = (id, 0) }
            seen += 1
        }
        if changed.resumed == true {
            resumes += 1
            compared = true
            resumeFrom = changed.watch ?? resumeFrom
            return kick()
        }
        if changed.all == true, let git = changed.git, tree.use(git) { try? JSONEncoder().encode(git).write(to: Self.gitFile(manifest.url), options: .atomic) }
        if changed.all == true, let root = changed.tree {
            listing?.close()
            listing = nil
            boxWatches = changed.watching ?? true
            return compare(root: root, watch: changed.watch)
        }
        let valid = changed.paths.filter { SyncPath.valid($0.p) }
        if valid.count < changed.paths.count { notice = "\(NodeNames.name(pair.alias)) sent a path outside the folder" }
        let paths = valid.filter { !SyncPath.inLanding($0.p) }
        if changed.all == true {
            if changed.missing == true {
                listing?.close()
                listing = nil
                notice = "Sync paused · \(shownBox) is missing on \(NodeNames.name(pair.alias))"
                return
            }
            if let capped = changed.capped {
                listing?.close()
                listing = nil
                notice = "Sync paused · over \(capped.formatted()) files on \(NodeNames.name(pair.alias))" + (changed.biggest.map { " · most in \($0)" } ?? "")
                return
            }
            if listing == nil { listing = SyncLines.Writer(scratch.appendingPathComponent("box-\(UUID().uuidString).tsv")) }
            for path in paths where !(path.gone ?? false) {
                listing?.write(path.p, SyncStat(size: path.s ?? 0, mtime: path.m ?? 0, hash: path.h))
            }
            guard changed.more != true, let writer = listing else { return }
            writer.close()
            listing = nil
            guard !writer.failed else {
                try? FileManager.default.removeItem(at: writer.url)
                roundFailed = true
                notice = "Sync paused · couldn't write \(shownBox)'s file list on this Mac"
                return
            }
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

    private func kick() {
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
                if self.connection.isOnline, !self.owedWhole { self.resumeFrom = id }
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
                    if self.catchingUp {
                        await self.sleep(self.pace.wait(for: raw.count))
                        await self.heldBack()
                        guard !Task.isCancelled, self.started else { return }
                    }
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
            let written = await Task.detached(priority: .utility) { Self.treeList(manifest: manifest, listed: listedNow, equal: equalNow, into: file) }.value
            guard !Task.isCancelled, self.started, written else {
                try? FileManager.default.removeItem(at: file)
                if !written, !Task.isCancelled { self.treeFailed() }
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

    private func treeFailed() {
        descent = nil
        treeOff = true
        HostLog.note(pair.alias, "sync", "tree compare failed · whole list")
        if started, connection.isOnline { watch() }
    }

    @discardableResult
    nonisolated static func treeList(manifest: SyncManifest, listed: [String: SyncFolders.Listing], equal: Set<String>, into file: URL) -> Bool {
        let writer = SyncLines.Writer(file)
        for (folder, listing) in listed {
            for (name, stat) in listing.files { writer.write(folder.isEmpty ? name : folder + "/" + name, stat) }
        }
        let reader = SyncLines.Reader(manifest.url)
        while let (path, stat) = reader.next() {
            if agreedStands(path, listed: listed, equal: equal) { writer.write(path, stat) }
        }
        writer.close()
        return !writer.failed && !reader.failed
    }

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
        caughtUp()
    }

    nonisolated package enum Act: Equatable, Sendable { case agree, push, pull, deleteMac, deleteBox, both }

    nonisolated package static func decide(mac: SyncStat?, box: SyncStat?, agreed: SyncStat?, seed: Bool = false) -> Act {
        if SyncStat.same(mac, box) { return .agree }
        if seed { return mac != nil ? .push : .deleteBox }
        if SyncStat.same(mac, agreed) { return box != nil ? .pull : .deleteMac }
        if SyncStat.same(box, agreed) { return mac != nil ? .push : .deleteBox }
        if mac == nil { return .pull }
        if box == nil { return .push }
        return .both
    }

    func whole(_ boxFile: URL) async {
        defer { try? FileManager.default.removeItem(at: boxFile) }
        guard tree.rootExists else {
            notice = "Sync paused · \(shownMac) is missing on this Mac"
            return
        }
        let seed = pair.fresh == true && !manifest.exists
        if seed {
            var settled = pair
            settled.fresh = nil
            SyncPairs.save(settled, defaults)
        }
        tree.forgetAll()
        let work = SyncRound(tree: tree, manifest: manifest, scratch: scratch, alias: pair.alias, caseless: caseless, hashes: hashes)
        let plan = await Task.detached(priority: .utility) { work.whole(boxFile: boxFile, seed: seed) }.value
        defer { try? FileManager.default.removeItem(at: plan.agreedFile) }
        roundFailed = true
        guard started, allowed(plan, whole: true) else { return }
        guard await carry(plan, low: true), !partialCopy else { return missed(mac: [], box: [:], whole: true) }
        manifest.replace(with: plan.agreedFile)
        (owedMac, owedBox, owedWhole, misses, stalled) = ([], [:], false, 0, nil)
        roundFailed = false
    }

    private func changes(mac: Set<String>, box boxSide: [String: SyncStat?]) async {
        let work = SyncRound(tree: tree, manifest: manifest, scratch: scratch, alias: pair.alias, caseless: caseless, hashes: hashes)
        let plan = await Task.detached(priority: .utility) { work.changes(mac: mac, box: boxSide) }.value
        roundFailed = true
        guard started, allowed(plan, whole: false) else { return }
        guard await carry(plan, low: false), !partialCopy else { return missed(mac: mac, box: boxSide, whole: false) }
        let manifest = manifest, updates = plan.updates
        await Task.detached(priority: .utility) { manifest.apply(updates) }.value
        roundFailed = owing
        if !owing { (misses, stalled) = (0, nil) }
    }

    private var owing: Bool { owedWhole || !owedMac.isEmpty || !owedBox.isEmpty || retrying != nil }

    private func missed(mac: Set<String>, box boxSide: [String: SyncStat?], whole: Bool) {
        guard started else { return }
        owedWhole = owedWhole || whole
        owedMac.formUnion(mac)
        for (path, stat) in boxSide where owedBox.index(forKey: path) == nil { owedBox[path] = stat }
        misses += 1
        if partialCopy, misses > 1 { notice = "Sync paused · couldn't copy \(partialFiles.formatted()) \(partialFiles == 1 ? "file" : "files")" }
        if misses > 1 || !partialCopy { stalled = notice ?? "Sync paused" }
        guard !waitingRoute else { return }
        retrying?.cancel()
        let wait = misses > 1 ? missRetry : .zero, sleep = sleep
        retrying = Task { [weak self] in
            if wait > .zero { await sleep(wait) }
            guard !Task.isCancelled, let self, self.started else { return }
            self.retrying = nil
            self.payBack()
        }
    }

    private func payBack() {
        if owedWhole {
            guard connection.isOnline else { return }
            (owedMac, owedBox, owedWhole) = ([], [:], false)
            return watch()
        }
        macPending.formUnion(owedMac)
        for (path, stat) in owedBox where boxPending.index(forKey: path) == nil { boxPending[path] = stat }
        (owedMac, owedBox) = ([], [:])
        kick()
    }

    private func allowed(_ plan: SyncPlan, whole: Bool) -> Bool {
        if plan.incomplete {
            notice = "Sync paused · couldn't read all of \(shownMac)"
            return false
        }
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

    package static let bulk = 10

    private func carry(_ plan: SyncPlan, low: Bool) async -> Bool {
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
        var box = self.box
        if let channel, !box.overPipe { box = await channel.box() }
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
        partialCopy = false
        partialFiles = 0
        guard started else { return false }
        let rsync = plan.pulls + plan.pushes > 0 || !plan.both.isEmpty ? Self.rsyncArguments(box, low: low) + Self.converge : []
        for (from, to) in plan.renames where tree.plain(from) && tree.plain(to) { _ = rename(tree.url(from).path, tree.url(to).path) }
        if !plan.both.isEmpty {
            let landing = scratch.appendingPathComponent("both-\(UUID().uuidString)", isDirectory: true)
            let list = landing.appendingPathExtension("txt")
            var kept = false
            defer {
                if !kept { try? FileManager.default.removeItem(at: landing) }
                try? FileManager.default.removeItem(at: list)
            }
            try? FileManager.default.createDirectory(at: landing, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: list.path, contents: Data(plan.both.map { $0.path + "\n" }.joined().utf8))
            let landed = await batches(list) { @MainActor [self] chunk, _ in
                ok(await paced(rsync + BoxLanding.rsyncSafety + ["--files-from=" + chunk.path, remote, landing.path + "/"], low), whole: true)
            }
            guard landed, started else { return false }
            let root = tree.root
            let copies = plan.both.map(\.copy)
            for (path, copy) in plan.both {
                let into = tree.url(copy)
                let placed = tree.plain(copy) && !FileManager.default.fileExists(atPath: into.path) && Self.place(landing.appendingPathComponent(path), at: into)
                guard placed else {
                    kept = true
                    HostLog.note(pair.alias, "sync", "kept both failed · \(copy) · landing kept at \(landing.path)")
                    notice = "Sync paused · couldn't keep \(URL(fileURLWithPath: copy).lastPathComponent)"
                    return false
                }
            }
            await FileBytes.off { BoxLanding.quarantine(pulled: copies, folders: [], under: root) }
            let copyList = landing.appendingPathExtension("copies.txt")
            defer { try? FileManager.default.removeItem(at: copyList) }
            FileManager.default.createFile(atPath: copyList.path, contents: Data(copies.map { $0 + "\n" }.joined().utf8))
            let sent = await batches(copyList) { @MainActor [self] chunk, _ in
                ok(await paced(rsync + ["--ignore-existing", "--files-from=" + chunk.path, mac, remote], low), whole: true)
            }
            guard sent else { return false }
        }
        guard started else { return false }
        if plan.pulls > 0 {
            let root = tree.root
            let pulled = await batches(plan.pullList) { @MainActor [self] chunk, paths in
                let (names, made) = await FileBytes.off {
                    let names = BoxLanding.listed(chunk)
                    return (names, BoxLanding.missingFolders(names, under: root))
                }
                let went = ok(await paced(rsync + BoxLanding.rsyncSafety + ["--files-from=" + chunk.path, remote, mac], low), files: paths)
                await FileBytes.off { BoxLanding.quarantine(pulled: names, folders: made, under: root) }
                guard went else { return false }
                carried += paths
                return true
            }
            guard pulled else { return false }
        }
        guard started else { return false }
        for path in plan.deleteMac where tree.plain(path) {
            try? FileManager.default.removeItem(at: tree.url(path))
            removeEmptyFolders(above: path)
        }
        guard started else { return false }
        if !plan.deleteBox.isEmpty {
            if let why = await Self.deleteOnBox(plan.deleteBox, in: pair.box, files: connection) {
                notice = "Sync paused · " + why
                return false
            }
        }
        guard started else { return false }
        if plan.pushes > 0 {
            let pushed = await batches(plan.pushList) { @MainActor [self] chunk, paths in
                guard ok(await paced(rsync + ["--files-from=" + chunk.path, mac, remote], low), files: paths) else { return false }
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

    private func batches(_ list: URL, _ run: @Sendable (URL, Int) async -> Bool) async -> Bool {
        do {
            return try await SyncBatch.each(list, in: scratch, size: batch, run)
        } catch {
            notice = "Sync paused · couldn't write a list (\(error.localizedDescription))"
            return false
        }
    }

    nonisolated static func place(_ landed: URL, at into: URL) -> Bool {
        var info = Darwin.stat()
        guard lstat(landed.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        try? FileManager.default.createDirectory(at: into.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? FileManager.default.moveItem(at: landed, to: into)) != nil
    }

    static let converge = ["--ignore-times"]

    enum Copied: Equatable { case done, partial, failed }

    static func copied(_ status: Int32, whole: Bool) -> Copied {
        if status == 0 { return .done }
        return !whole && [23, 24].contains(status) ? .partial : .failed
    }

    private func ok(_ output: SyncProcess.Output, whole: Bool = false, files: Int = 0) -> Bool {
        guard started else { return false }
        switch Self.copied(output.status, whole: whole) {
        case .done: return true
        case .partial:
            partialCopy = true
            partialFiles += files
            HostLog.note(pair.alias, "sync", "partial copy exit \(output.status) · round not recorded")
            return true
        case .failed:
            paused(status: output.status, said: output.said)
            return false
        }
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

    package func resume() {
        guard started, waitingRoute else { return }
        waitingRoute = false
        routeRetryTask?.cancel()
        routeRetryTask = nil
        channel?.renew()
        if connection.isOnline { watch() }
    }

    static func rsyncArguments(_ box: SyncBox, low: Bool) -> [String] {
        ["-a", "-z", "--timeout=\(rsyncTimeout)"] + box.rsyncOptions(low, remoteTimeout: boxRsyncTimeout)
    }

    static let rsyncTimeout = 60
    static let boxRsyncTimeout = 120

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

package final class SyncPlan: @unchecked Sendable {
    let pushList: URL
    let pullList: URL
    let push: SyncLines.Writer
    let pull: SyncLines.Writer
    package var pushes = 0, pulls = 0
    package var deleteMac: [String] = []
    package var deleteBox: [String] = []
    package var both: [(path: String, copy: String)] = []
    package var renames: [(from: String, to: String)] = []
    let agreedFile: URL
    var updates: [String: SyncStat?] = [:]
    var agreedBefore = 0
    var macFiles = 0, boxFiles = 0
    package var skippedLinks = false
    package var clash: String?
    var incomplete = false

    init(scratch: URL) {
        let id = UUID().uuidString
        pushList = scratch.appendingPathComponent("push-\(id).txt")
        pullList = scratch.appendingPathComponent("pull-\(id).txt")
        agreedFile = scratch.appendingPathComponent("agreed-\(id).tsv")
        push = SyncLines.Writer(pushList)
        pull = SyncLines.Writer(pullList)
    }
}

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

    func hashed(_ path: String, _ mac: SyncStat?, box: SyncStat?, agreed: SyncStat?, touched: Bool) -> SyncStat? {
        guard let mac, mac.hash == nil else { return mac }
        let differs = [agreed, box].contains { other in other.map { $0.hash != nil && $0.size == mac.size && $0.mtime != mac.mtime } ?? false }
        let ambiguous = box.map { $0.hash != nil && $0.size == mac.size && $0.mtime == mac.mtime } == true
            && (touched || agreed?.hash == nil || agreed?.hash != box?.hash)
        return differs || ambiguous ? hashes.stat(tree, path) ?? mac : mac
    }

    static func merged(_ mac: SyncStat?, _ box: SyncStat?) -> SyncStat? {
        guard var mac, mac.hash == nil, let box, box.hash != nil, box.size == mac.size, box.mtime == mac.mtime else { return mac }
        mac.hash = box.hash
        return mac
    }

    func fold(_ path: String) -> String {
        caseless ? path.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil) : path
    }

    package func whole(boxFile: URL, seed: Bool) -> SyncPlan {
        let plan = SyncPlan(scratch: scratch)
        let macFile = scratch.appendingPathComponent("mac-\(UUID().uuidString).tsv")
        defer { try? FileManager.default.removeItem(at: macFile) }
        let writer = SyncLines.Writer(macFile)
        let walked = tree.each { path, stat in
            guard SyncPath.valid(path) else { return }
            writer.write(path, stat)
            plan.macFiles += 1
        }
        writer.close()
        let sorted = SyncLines.sortNow(macFile) && SyncLines.sortNow(boxFile)
        if !walked || writer.failed || !sorted { plan.incomplete = true }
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
            if SyncPath.inLanding(path) { continue }
            guard tree.plain(path), !clashing.contains(fold(path)) else {
                if let old { agreed.write(path, old) }
                if !tree.plain(path) { plan.skippedLinks = true }
                continue
            }
            let mac = hashed(path, macListed, box: boxStat, agreed: old, touched: false)
            let act = HostSync.decide(mac: mac, box: boxStat, agreed: old, seed: seed)
            if act == .pull { pulled[fold(path)] = path }
            for (p, stat) in take(act, path, mac: mac, box: boxStat, into: plan, taken: &taken) {
                if let stat { agreed.write(p, stat) }
            }
        }
        caseRenames(plan, pulled: pulled)
        agreed.close()
        if !SyncLines.sortNow(plan.agreedFile) || agreed.failed || scan.failed || macs.failed || boxes.failed || olds.failed { plan.incomplete = true }
        plan.push.close()
        plan.pull.close()
        if plan.push.failed || plan.pull.failed { plan.incomplete = true }
        return plan
    }

    package func changes(mac: Set<String>, box boxSide: [String: SyncStat?]) -> SyncPlan {
        let plan = SyncPlan(scratch: scratch)
        defer {
            plan.push.close()
            plan.pull.close()
            if plan.push.failed || plan.pull.failed { plan.incomplete = true }
        }
        let macTouched = mac.filter { SyncPath.valid($0) && !tree.ignored($0) }
        let touched = macTouched.union(boxSide.keys)
        var paths = Set<String>()
        for path in macTouched {
            paths.insert(path)
            let (files, complete) = tree.listChecked(at: path)
            if !complete { plan.incomplete = true }
            paths.formUnion(files.keys)
        }
        for (path, stat) in boxSide where stat != nil { paths.insert(path) }
        let (agreed, count) = manifest.lookup(touched)
        plan.agreedBefore = count
        paths.formUnion(agreed.keys)
        func boxNow(_ path: String) -> SyncStat? {
            if let said = boxSide[path] { return said }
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
            let listed = tree.stat(path)
            if listed == nil, !tree.listChecked(at: path).complete { plan.incomplete = true }
            let macNow = hashed(path, listed, box: boxStat, agreed: agreed[path], touched: macTouched.contains { $0 == path || path.hasPrefix($0 + "/") })
            let act = HostSync.decide(mac: macNow, box: boxStat, agreed: agreed[path])
            if act == .agree, SyncStat.same(macNow, agreed[path]) {
                if let now = Self.merged(macNow, boxStat), now != agreed[path] { plan.updates[path] = .some(now) }
                continue
            }
            if act == .pull { pulled[fold(path)] = path }
            for (p, stat) in take(act, path, mac: macNow, box: boxStat, into: plan, taken: &taken) { plan.updates[p] = .some(stat) }
        }
        caseRenames(plan, pulled: pulled)
        return plan
    }

    private func caseRenames(_ plan: SyncPlan, pulled: [String: String]) {
        guard caseless, !pulled.isEmpty else { return }
        plan.deleteMac.removeAll { path in
            guard let to = pulled[fold(path)], to != path else { return false }
            plan.renames.append((path, to))
            return true
        }
    }

    private func take(_ act: HostSync.Act, _ path: String, mac: SyncStat?, box: SyncStat?, into plan: SyncPlan, taken: inout Set<String>) -> [(String, SyncStat?)] {
        switch act {
        case .agree:
            return [(path, Self.merged(mac, box))]
        case .push:
            plan.push.raw(path + "\n")
            plan.pushes += 1
            return [(path, mac.flatMap { $0.hash == nil ? hashes.stat(tree, path) ?? $0 : $0 })]
        case .pull:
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
            plan.push.raw(path + "\n")
            plan.pushes += 1
            return [(path, mac), (copy, box)]
        }
    }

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

extension HostSync {
    package enum Start: Equatable, Sendable {
        case toBox
        case toMac
        case merge
    }

    package enum Check: Equatable, Sendable {
        case go(Start)
        case ask(String, Start)
        case refuse(String)
    }

    package static let askBytes: Int64 = 1 << 30
    static let askFiles = 20_000

    package static let mergeQuestion = "Both have files · Merge (keeps both on conflicts)"

    private static let landingHex = String(repeating: "[0-9a-fA-F]", count: 8)

    static let boxCountScript = """
        [ -d "$1" ] || { echo missing; exit 0; }
        n=$(find "$1" \\( -name .git -o -name .build -o -name node_modules -o -name '.kore-copy-*' -o -name '.*.kore-\(landingHex)' \\) -prune -o -type f ! -name .DS_Store -print 2>/dev/null | wc -l)
        k=$(du -sk "$1" 2>/dev/null | cut -f1)
        f=$(df -Pk "$1" | tail -1 | awk '{print $4}')
        echo "$n ${k:-0} ${f:-0}"
        """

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

    @discardableResult
    package static func pair(mac: URL, alias: String, box: String, root: URL = HostCache.root(), defaults: UserDefaults = .standard) -> SyncPair {
        let pair = SyncPair(mac: mac.standardizedFileURL.path, alias: alias, box: box)
        forget(pair, root: root)
        SyncPairs.save(pair, defaults)
        return pair
    }

    package static func unpair(alias: String, box: String, root: URL = HostCache.root(), defaults: UserDefaults = .standard) {
        guard let pair = SyncPairs.pair(alias: alias, box: box, defaults) else { return }
        live[pair.mac]?.stop()
        SyncPairs.remove(alias: alias, box: box, defaults)
        forget(pair, root: root)
    }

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
        try? FileManager.default.removeItem(at: gitFile(files.manifest))
        try? FileManager.default.removeItem(at: files.scratch)
    }
}

@MainActor @Observable
package final class SyncPairList {
    package static let shared = SyncPairList()

    package private(set) var pairs: [SyncPair]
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

    @ObservationIgnored private var holders: [ObjectIdentifier: Int] = [:]
    @ObservationIgnored private var kept: [String: (pair: SyncPair, sync: HostSync, connection: HostConnection)] = [:]
    @ObservationIgnored private var keeping = false
    var keptPairs: Set<String> { Set(kept.keys) }
    @ObservationIgnored package var makeSync: @MainActor (SyncPair, HostConnection) -> HostSync? = { pair, connection in
        HostSync(pair: pair, connection: connection)
    }
    @ObservationIgnored package var link: @MainActor (String) -> HostConnection = { HostConnection.named($0) }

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

    package func relinquish(_ sync: HostSync) {
        let id = ObjectIdentifier(sync)
        let left = max(0, (holders[id] ?? 0) - 1)
        holders[id] = left == 0 ? nil : left
        if left == 0 {
            sync.stop()
            followMirrors()
        }
    }

    @ObservationIgnored package var activeHere: @MainActor (SyncPair) -> Bool = { _ in false }

    package func sideChanged() { if keeping { keep() } }

    package func startKeeping() {
        keeping = true
        keep()
    }

    package func keep() {
        let wanted = keeping ? Dictionary(pairs.filter { $0.keepsSyncing || activeHere($0) }.map { ($0.mac, $0) }, uniquingKeysWith: { _, b in b }) : [:]
        for (mac, held) in kept where !(wanted[mac]?.sameFolders(held.pair) ?? false) || !held.sync.isRunning {
            kept[mac] = nil
            relinquish(held.sync)
            held.connection.release(.keep)
        }
        for (mac, pair) in wanted where kept[mac] == nil {
            let connection = link(pair.alias)
            guard !connection.forgotten else { continue }
            connection.retain(.keep)
            guard let sync = acquire(pair, connection: connection) else {
                connection.release(.keep)
                continue
            }
            kept[mac] = (pair, sync, connection)
        }
        followMirrors()
    }

    static let chatsKey = "syncChats"
    @ObservationIgnored private var mirrors: [String: ChatMirrorBatches] = [:]
    @ObservationIgnored package var onMirrorBatch: (@MainActor (String, String) -> Void)?
    package private(set) var chatToggles = 0

    private func toggles() -> [String: Bool] { defaults.dictionary(forKey: Self.chatsKey) as? [String: Bool] ?? [:] }

    package func syncs(_ pair: SyncPair, chatId: String) -> Bool {
        _ = chatToggles
        return toggles()[pair.alias + "/" + chatId] ?? pair.syncsChats
    }

    package func setSyncs(_ on: Bool, pair: SyncPair, chatId: String) {
        var all = toggles()
        all[pair.alias + "/" + chatId] = on
        defaults.set(all, forKey: Self.chatsKey)
        chatToggles &+= 1
        mirrors[pair.mac]?.refresh()
    }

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

    package func mirrors(mac: String) -> ChatMirrorBatches? { mirrors[mac] }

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

    package func setKeepsSyncing(_ on: Bool, mac: String) {
        guard var pair = pairs.first(where: { $0.mac == mac }) else { return }
        pair.background = on ? nil : false
        SyncPairs.save(pair, defaults)
        reload()
    }

    package func pair(alias: String, box: String) -> SyncPair? { pairs.first { SyncPairs.sameBox($0.alias, alias) && $0.box == box } }

    package func around(alias: String, box: String) -> SyncPair? { SyncPairs.around(alias: alias, box: box, in: pairs) }

    package func refusal(mac: URL, alias: String, box: String) -> String? { SyncPairs.refusal(mac: mac, alias: alias, box: box, in: pairs) }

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
