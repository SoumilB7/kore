import Foundation

// Kore's resource guard (scratch/resource-guard/PROPOSAL.md): when the work a chat or a Kore
// terminal started is about to take the Mac down (memory, and the disk swap needs, running out
// within minutes), Kore ends that work, and only that work. No limits: a heavy build is never
// stopped; only the signature of a Mac about to freeze is. 2026-12-03 19:43: two builds, a
// storyline gate and a 5.4 GB model download filled swap's room on the disk and froze the Mac.
//
// This file is pure (readings in, decisions out) so tests run it on a virtual clock; the Mac's
// readers and the signals are in ResourceGuardDarwin.swift, the app's side in KoreUI.

/// Who started a process: a chat (its id) or a Kore terminal (its id).
public enum GuardOwner: Hashable, Sendable, CustomStringConvertible {
    case chat(String)
    case terminal(String)

    /// The variables Kore starts a chat's CLI and a terminal's shell with. Not secret: they only
    /// name the owner. Kore reads them where it starts the process (`GuardRoots.started`); macOS
    /// shows no other process's environment, so what the CLI starts is placed by ancestry.
    public static let chatVariable = "KORE_CHAT"
    public static let terminalVariable = "KORE_TERMINAL"

    public init?(environment: [String: String]) {
        if let id = environment[Self.chatVariable], !id.isEmpty { self = .chat(id) }
        else if let id = environment[Self.terminalVariable], !id.isEmpty { self = .terminal(id) }
        else { return nil }
    }

    public var variables: [String: String] {
        switch self {
        case .chat(let id): [Self.chatVariable: id]
        case .terminal(let id): [Self.terminalVariable: id]
        }
    }

    public var description: String {
        switch self {
        case .chat(let id): "chat:\(id)"
        case .terminal(let id): "terminal:\(id)"
        }
    }
}

/// The Mac's memory and disk at one moment. `at` is seconds on a monotonic clock.
public struct GuardReading: Sendable, Equatable {
    public var at: Double
    /// The kernel's pressure level: 1 normal, 2 warn, 4 critical.
    public var pressure: Int
    /// The kernel's free-memory percentage (`kern.memorystatus_level`).
    public var freePercent: Int
    public var swapUsed: Int64
    public var compressed: Int64
    /// Free bytes on the volume swap lives on.
    public var diskFree: Int64
    /// Linux: memory left before the OOM killer (MemAvailable + SwapFree, or the memory cgroup's
    /// max − current when lower). Swap there is a fixed partition or file, not the disk's room,
    /// so this is the room the signature measures. nil on the Mac.
    public var memoryLeft: Int64?
    /// Linux: the swap there is (SwapTotal; 0 without swap). nil on the Mac.
    public var swapTotal: Int64?

    public init(at: Double, pressure: Int, freePercent: Int, swapUsed: Int64, compressed: Int64, diskFree: Int64,
                memoryLeft: Int64? = nil, swapTotal: Int64? = nil) {
        self.at = at
        self.pressure = pressure
        self.freePercent = freePercent
        self.swapUsed = swapUsed
        self.compressed = compressed
        self.diskFree = diskFree
        self.memoryLeft = memoryLeft
        self.swapTotal = swapTotal
    }

    /// Memory is short: the kernel says so, or under a fifth is free.
    public var pressured: Bool { pressure >= 2 || freePercent < 20 }
}

/// One process, as the guard reads it.
public struct GuardProcess: Sendable, Hashable {
    public var pid: Int32
    public var ppid: Int32
    /// Start time (seconds since 1970): with the pid, its identity (pids are reused).
    public var start: Double
    public var name: String
    /// Physical footprint, compressed pages included (what Activity Monitor's Memory shows).
    public var footprint: Int64
    /// Bytes written to disk over its life.
    public var written: Int64

    public init(pid: Int32, ppid: Int32, start: Double, name: String, footprint: Int64, written: Int64) {
        self.pid = pid
        self.ppid = ppid
        self.start = start
        self.name = name
        self.footprint = footprint
        self.written = written
    }

    public struct Identity: Hashable, Sendable {
        public var pid: Int32
        public var start: Double
        public init(pid: Int32, start: Double) { self.pid = pid; self.start = start }
    }
    public var identity: Identity { Identity(pid: pid, start: start) }
}

/// The guard's thresholds, relative to this Mac's memory: a 16 GB Mac acts on swap and disk
/// growing 1 GB a minute, a 64 GB one on 4. About 2× from what a normal heavy build shows.
public struct GuardThresholds: Sendable, Equatable {
    public var ram: Int64
    /// How long pressure must hold before anything counts.
    public var sustain: Double = 30
    /// The window growth is measured over.
    public var window: Double = 60
    /// Swap or disk-room use per minute that counts as growth.
    public var growthPerMinute: Int64
    /// Minutes left (as seconds) at which Kore stops the work, and at which it only says so.
    public var stopWithin: Double = 180
    public var noticeWithin: Double = 480
    /// Disk kept back: swap can't use it all.
    public var reserve: Int64 = 2 << 30
    /// A culprit's share of the growth: at least this fraction, or `culpritBytes`.
    public var culpritShare: Double = 1.0 / 3
    public var culpritBytes: Int64
    /// After a stop, how long before the next culprit.
    public var cooldown: Double = 15
    /// How long a verdict must hold before it counts: a big file copied in a second moves the
    /// disk's free space as fast as a runaway does, but not for long.
    public var confirm: Double = 10
    /// Swap past this and still growing is a thrash even with disk to spare.
    public var thrashSwap: Int64
    /// Linux: memory kept back before the OOM killer acts, and swap this nearly full is a thrash
    /// (of SwapTotal: a box's swap is fixed, often smaller than its RAM, or none).
    public var memoryReserve: Int64
    public var thrashSwapShare: Double = 0.9
    /// Linux: memory left is read without the disk's noise (no file copies move it), so its
    /// window and holds are shorter (PSI's avg10 is a 10 s average already). A projection alone
    /// (running out within `noticeWithin`) only says so: a stop needs a real stall (PSI some ≥ 10
    /// on the box or its cgroup, held `linuxSustain`), or memory left under the stop floor
    /// (`stopFloor`: the reserve, or `floorSeconds` of the current growth, whichever is more:
    /// anonymous memory without swap stalls nothing before the OOM, so a fast runaway's only
    /// sign is how fast it goes; mybox, 10 MB/s in 1 GB: stopped with ~200 MB left). A
    /// normal heavy build is never stopped on a projection.
    public var linuxWindow: Double = 30
    public var linuxSustain: Double = 4
    public var linuxConfirm: Double = 4
    public var floorSeconds: Double = 20

    /// Linux: memory left under this, still growing, is a stop at once.
    public func stopFloor(_ m: GuardMargins) -> Int64 {
        max(memoryReserve, Int64(floorSeconds * Double(max(m.growthPerMinute, m.recentPerMinute, 0)) / 60))
    }
    /// SIGTERM, then SIGKILL this long after for what's left.
    public var killGrace: Double = 3

    public init(ram: Int64) {
        self.ram = ram
        growthPerMinute = ram / 16
        culpritBytes = ram / 8
        thrashSwap = ram
        memoryReserve = max(ram / 32, 64 << 20)
    }
}

/// How close the Mac is to the edge, from its readings over the window.
public struct GuardMargins: Sendable, Equatable, CustomStringConvertible {
    /// Seconds memory has been short without a break.
    public var pressuredFor: Double
    /// Swap + compressor growth, or disk room lost (whichever is faster), per minute, over the window.
    public var growthPerMinute: Int64
    /// The same over the window's last third: still growing?
    public var recentPerMinute: Int64
    /// Seconds until swap has no room left at this rate; nil when nothing is shrinking it.
    public var secondsLeft: Double?
    public var swapUsed: Int64
    public var diskFree: Int64
    /// Linux: memory left before OOM, and the swap there is (growth above is that memory's loss).
    public var memoryLeft: Int64? = nil
    public var swapTotal: Int64? = nil
    /// Linux: seconds of real stall (PSI some ≥ 10) without a break.
    public var stalledFor: Double? = nil

    public var description: String {
        let gb = { (b: Int64) in String(format: "%.2f", Double(b) / 1_073_741_824) }
        return "pressured=\(Int(pressuredFor))s growth=\(gb(growthPerMinute))GB/min recent=\(gb(recentPerMinute))GB/min "
            + "left=\(secondsLeft.map { "\(Int($0))s" } ?? "-") swap=\(gb(swapUsed))GB disk=\(gb(diskFree))GB"
            + (memoryLeft.map { " memoryLeft=\(gb($0))GB swapTotal=\(gb(swapTotal ?? 0))GB stalled=\(Int(stalledFor ?? 0))s" } ?? "")
    }
}

public enum GuardVerdict: Sendable, Equatable {
    case calm
    /// Minutes away: worth a line, nothing stopped.
    case notice(GuardMargins)
    /// About to freeze: stop the culprit.
    case extreme(GuardMargins)
}

/// The signature of a Mac about to freeze, from readings every couple of seconds. Every
/// condition needs its window, never one sample: pressure held `sustain` seconds, growth over
/// `window` and still going, and swap's room gone within `stopWithin` (or swap past RAM).
public struct GuardSignature: Sendable {
    public let thresholds: GuardThresholds
    private var readings: [GuardReading] = []
    private var pressuredSince: Double?
    /// Linux: a real stall (PSI some ≥ 10, the box's or its cgroup's) since.
    private var stalledSince: Double?
    /// Linux: memory left under the floor, still going, this reading: a stop without waiting.
    private var underFloor = false
    private var noticeSince: Double?
    private var extremeSince: Double?

    public init(_ thresholds: GuardThresholds) { self.thresholds = thresholds }

    /// Linux readings (memory left before OOM) use the shorter window and holds.
    private var linux: Bool { readings.last?.memoryLeft != nil }
    private var window: Double { linux ? thresholds.linuxWindow : thresholds.window }
    private var sustain: Double { linux ? thresholds.linuxSustain : thresholds.sustain }
    private var confirm: Double { linux ? thresholds.linuxConfirm : thresholds.confirm }

    public mutating func add(_ r: GuardReading) {
        readings.append(r)
        let keep = r.at - window - 10
        readings.removeAll { $0.at < keep }
        // On Linux, memory running out within the notice window is pressure, whatever PSI says.
        let runningOut = r.memoryLeft != nil && (margins?.secondsLeft).map { $0 < thresholds.noticeWithin } == true
        if r.pressured || runningOut { if pressuredSince == nil { pressuredSince = r.at } } else { pressuredSince = nil }
        if r.memoryLeft != nil, r.pressure >= 2 { if stalledSince == nil { stalledSince = r.at } } else { stalledSince = nil }
        let verdict = raw
        underFloor = false
        if case .extreme(let m) = verdict, let left = m.memoryLeft, left < thresholds.stopFloor(m) { underFloor = true }
        switch verdict {
        case .calm: noticeSince = nil; extremeSince = nil
        case .notice: if noticeSince == nil { noticeSince = r.at }; extremeSince = nil
        case .extreme: if noticeSince == nil { noticeSince = r.at }; if extremeSince == nil { extremeSince = r.at }
        }
    }

    /// Readings stop when the guard disarms; the next arming starts a fresh window.
    public mutating func reset() {
        readings = []
        pressuredSince = nil
        stalledSince = nil
        underFloor = false
        noticeSince = nil
        extremeSince = nil
    }

    public var margins: GuardMargins? {
        guard let now = readings.last else { return nil }
        let t = thresholds
        // The window: the reading nearest `window` seconds back; there must be one that old.
        let window = window
        guard let then = readings.last(where: { $0.at <= now.at - window + 2 }), now.at - then.at >= window - 2 else { return nil }
        let recentFrom = readings.last(where: { $0.at <= now.at - window / 3 + 1 }) ?? then
        // Linux: memory left before OOM, and how fast it goes.
        if let left = now.memoryLeft, let leftThen = then.memoryLeft {
            func perMinute(_ a: GuardReading, _ b: GuardReading) -> Int64 {
                guard b.at > a.at, let x = a.memoryLeft, let y = b.memoryLeft else { return 0 }
                return Int64(Double(x - y) * 60 / (b.at - a.at))
            }
            let using = Double(leftThen - left) / (now.at - then.at)
            return GuardMargins(
                pressuredFor: pressuredSince.map { now.at - $0 } ?? 0, growthPerMinute: perMinute(then, now),
                recentPerMinute: perMinute(recentFrom, now),
                secondsLeft: using > 0 ? max(0, Double(left - t.memoryReserve) / using) : nil, swapUsed: now.swapUsed,
                diskFree: now.diskFree, memoryLeft: left, swapTotal: now.swapTotal,
                stalledFor: stalledSince.map { now.at - $0 } ?? 0)
        }
        func perMinute(_ a: GuardReading, _ b: GuardReading) -> Int64 {
            let seconds = b.at - a.at
            guard seconds > 0 else { return 0 }
            let swap = (b.swapUsed + b.compressed) - (a.swapUsed + a.compressed)
            let room = a.diskFree - b.diskFree
            return Int64(Double(max(swap, room)) * 60 / seconds)
        }
        let growth = perMinute(then, now)
        let roomPerSecond = Double(then.diskFree - now.diskFree) / (now.at - then.at)
        let swapPerSecond = Double((now.swapUsed + now.compressed) - (then.swapUsed + then.compressed)) / (now.at - then.at)
        let using = max(roomPerSecond, swapPerSecond)
        let room = Double(now.diskFree - t.reserve)
        return GuardMargins(
            pressuredFor: pressuredSince.map { now.at - $0 } ?? 0, growthPerMinute: growth,
            recentPerMinute: perMinute(recentFrom, now),
            secondsLeft: using > 0 ? max(0, room / using) : nil, swapUsed: now.swapUsed, diskFree: now.diskFree)
    }

    /// The verdict once it has held `confirm` seconds.
    public var verdict: GuardVerdict {
        guard let now = readings.last?.at, let m = margins else { return .calm }
        if underFloor { return .extreme(m) }
        if let since = extremeSince, now - since >= confirm { return .extreme(m) }
        if let since = noticeSince, now - since >= confirm { return .notice(m) }
        return .calm
    }

    /// This reading's verdict alone.
    private var raw: GuardVerdict {
        guard let m = margins else { return .calm }
        let t = thresholds
        if let left = m.memoryLeft {
            // Linux: the projection says so; a stall or the floor stops.
            guard m.growthPerMinute >= t.growthPerMinute, m.recentPerMinute >= t.growthPerMinute / 2 else { return .calm }
            if left < t.stopFloor(m) { return .extreme(m) }
            if (m.stalledFor ?? 0) >= sustain {
                if let s = m.secondsLeft, s < t.stopWithin { return .extreme(m) }
                if let total = m.swapTotal, total > 0, Double(m.swapUsed) >= Double(total) * t.thrashSwapShare { return .extreme(m) }
            }
            if m.pressuredFor >= sustain, let s = m.secondsLeft, s < t.noticeWithin { return .notice(m) }
            return .calm
        }
        guard m.pressuredFor >= sustain, m.growthPerMinute >= t.growthPerMinute, m.recentPerMinute >= t.growthPerMinute / 2 else { return .calm }
        if let left = m.secondsLeft, left < t.stopWithin { return .extreme(m) }
        if m.swapUsed > t.thrashSwap { return .extreme(m) }
        if let left = m.secondsLeft, left < t.noticeWithin { return .notice(m) }
        return .calm
    }
}

/// What a chat or terminal started, as one unit Kore can end: a command under the CLI (a Bash
/// tool's shell and everything below it), one a launchd job runs for it, or the CLI itself.
public struct GuardUnit: Sendable, Equatable {
    public var owner: GuardOwner
    /// The unit's top process: the CLI's (or shell's) child the work is under, or the CLI.
    public var top: GuardProcess.Identity
    public var members: [GuardProcess.Identity]
    /// The CLI or shell itself (never ended for a command: only for its own growth).
    public var isRoot: Bool
    public var footprint: Int64
    /// Footprint growth plus bytes written, over the window.
    public var growth: Int64
    /// The process that grew most: what the line names.
    public var grower: GuardProcess
    /// The process the line names the work by (the first that isn't a shell or wrapper on the way
    /// from the top to the grower).
    public var named: GuardProcess
}

/// Which process belongs to which chat or terminal: under a CLI or shell Kore started (a root),
/// or under a process the guard saw there before its parent went (`memory`: a nohup'd dev server,
/// a double-forked daemon keep their owner), or under a launchd job's caller (`link`: `devrun`'s
/// jobs say which process started them). macOS no longer shows another process's environment,
/// so ancestry is the evidence: a process nothing ties to Kore's work is never anyone's.
public enum GuardAttribution {
    /// A process's place: whose, and the unit it's in.
    public struct Owned: Sendable, Equatable {
        public var owner: GuardOwner
        public var top: GuardProcess.Identity
        /// The root itself (the CLI or the terminal's shell).
        public var isRoot: Bool
        public init(owner: GuardOwner, top: GuardProcess.Identity, isRoot: Bool) {
            self.owner = owner
            self.top = top
            self.isRoot = isRoot
        }
    }

    /// Every process's owner now: `memory` (from earlier scans) is read and brought up to date.
    public static func owners(
        _ now: [GuardProcess], roots: [GuardProcess.Identity: GuardOwner], kore: Int32,
        memory: inout [GuardProcess.Identity: Owned], link: (GuardProcess) -> Int32?
    ) -> [Int32: Owned] {
        let byPID = Dictionary(now.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var owned: [Int32: Owned] = [:]
        for p in now where p.pid > 1 && p.pid != kore {
            var chain: [GuardProcess] = [p]
            var cur = p
            var found: Owned?
            for _ in 0..<64 {
                if let owner = roots[cur.identity] {
                    let top = chain.count >= 2 ? chain[chain.count - 2] : cur
                    found = Owned(owner: owner, top: top.identity, isRoot: chain.count == 1)
                    break
                }
                if let known = memory[cur.identity] {
                    // Itself, or an ancestor the guard placed before: the same unit (a remembered
                    // root's child is its own unit).
                    if cur.pid == p.pid { found = known }
                    else if known.isRoot { found = Owned(owner: known.owner, top: chain[chain.count - 2].identity, isRoot: false) }
                    else { found = Owned(owner: known.owner, top: known.top, isRoot: false) }
                    break
                }
                var parentPID = cur.ppid
                if parentPID <= 1, let caller = link(cur) { parentPID = caller }
                guard parentPID > 1, parentPID != kore, let parent = byPID[parentPID] else { break }
                chain.append(parent)
                cur = parent
            }
            if let found { owned[p.pid] = found }
        }
        var kept: [GuardProcess.Identity: Owned] = [:]
        for p in now { if let o = owned[p.pid] { kept[p.identity] = o } }
        memory = kept
        return owned
    }

    public static func units(
        now: [GuardProcess], then: [Int32: GuardProcess], roots: [GuardProcess.Identity: GuardOwner], kore: Int32,
        memory: inout [GuardProcess.Identity: Owned], link: (GuardProcess) -> Int32?
    ) -> [GuardUnit] {
        let owned = owners(now, roots: roots, kore: kore, memory: &memory, link: link)
        let byPID = Dictionary(now.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var groups: [String: (Owned, [GuardProcess])] = [:]
        for (pid, o) in owned {
            guard let p = byPID[pid] else { continue }
            let key = "\(o.owner)|\(o.top.pid)"
            groups[key, default: (o, [])].1.append(p)
        }
        return groups.values.compactMap { o, members in
            guard let top = byPID[o.top.pid], top.start == o.top.start else { return nil }
            var growth: Int64 = 0
            var grower = members[0]
            var growerBy: Int64 = .min
            for m in members {
                let before = then[m.pid].flatMap { $0.start == m.start ? $0 : nil }
                // One that started within the window: all of it is growth.
                let by = (m.footprint - (before?.footprint ?? 0)) + (m.written - (before?.written ?? 0))
                growth += by
                if by > growerBy { growerBy = by; grower = m }
            }
            return GuardUnit(owner: o.owner, top: top.identity, members: members.map(\.identity), isRoot: o.isRoot,
                             footprint: members.reduce(0) { $0 + $1.footprint }, growth: growth, grower: grower,
                             named: named(from: top, to: grower, byPID))
        }
        .sorted { $0.growth > $1.growth }
    }

    /// Shells, wrappers and launchers the line looks past.
    static let wrappers: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "env", "nice", "nohup", "timeout", "caffeinate",
                                        "kore-devrun", "devrun", "xcrun", "time", "sudo", "npx", "uv", "conda"]

    static func named(from top: GuardProcess, to grower: GuardProcess, _ byPID: [Int32: GuardProcess]) -> GuardProcess {
        var path: [GuardProcess] = [grower]
        var cur = grower
        while cur.pid != top.pid, let parent = byPID[cur.ppid], path.count < 64 {
            path.append(parent)
            cur = parent
        }
        return path.reversed().first { !wrappers.contains($0.name) } ?? grower
    }

    /// The culprit: the unit that grew most, when it grew by enough of the system's growth.
    public static func culprit(_ units: [GuardUnit], systemGrowth: Int64, thresholds: GuardThresholds) -> GuardUnit? {
        guard let top = units.first, top.growth > 0 else { return nil }
        let share = Int64(Double(max(systemGrowth, 0)) * thresholds.culpritShare)
        return top.growth >= min(max(share, 1), thresholds.culpritBytes) ? top : nil
    }
}

/// What the guard decided at a tick, for the app to do (or, in report-only mode, to log).
public enum GuardAction: Sendable, Equatable {
    /// Minutes away: one quiet line on the owner, once an episode.
    case notice(GuardUnit, GuardMargins)
    /// End `unit` (SIGTERM, then SIGKILL `killGrace` later), stop its owner's turn, say why.
    case stop(GuardUnit, GuardMargins)
    /// The growth is Docker's VM (the owner's or a chat's containers): named, never stopped.
    case docker(GuardMargins)
    /// Extreme, but nothing of Kore's grew enough to be the cause: nothing is stopped.
    case notOurs(GuardMargins)
}

/// The guard's decisions over time: readings in, at most one stop per `cooldown`.
public struct GuardEngine: Sendable {
    public let thresholds: GuardThresholds
    public private(set) var signature: GuardSignature
    /// Process snapshots by time, for growth over the window.
    private var snapshots: [(at: Double, processes: [Int32: GuardProcess])] = []
    private var noticed: Set<GuardOwner> = []
    /// Whose each process was when last seen: an orphan keeps its owner.
    private var memory: [GuardProcess.Identity: GuardAttribution.Owned] = [:]
    private var lastStop: Double?
    private var saidDocker = false
    private var saidNotOurs = false

    public init(_ thresholds: GuardThresholds) {
        self.thresholds = thresholds
        signature = GuardSignature(thresholds)
    }


    public mutating func disarm() {
        signature.reset()
        snapshots = []
        memory = [:]
        noticed = []
        lastStop = nil
        saidDocker = false
        saidNotOurs = false
    }

    /// One tick: the reading, the process table (read at every tick while armed: about 2 ms, and
    /// it keeps each orphan's owner), what started what (`roots`), Kore's pid, and the launchd
    /// jobs' callers (`link`).
    public mutating func tick(
        _ reading: GuardReading, processes: [GuardProcess]?, roots: [GuardProcess.Identity: GuardOwner], kore: Int32,
        link: (GuardProcess) -> Int32? = { _ in nil }
    ) -> [GuardAction] {
        signature.add(reading)
        // A new episode once memory is fine again: not under the kernel's pressure, and the
        // signature calm (on Linux the notice comes from the projection while PSI is idle).
        let calm = { if case .calm = signature.verdict { true } else { false } }()
        if !reading.pressured && calm {
            noticed = []
            saidDocker = false
            saidNotOurs = false
        }
        guard let processes else {
            snapshots = []
            return []
        }
        let now = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        snapshots.append((reading.at, now))
        snapshots.removeAll { $0.at < reading.at - thresholds.window - 10 }
        let then = snapshots.last(where: { $0.at <= reading.at - thresholds.window + 2 })?.processes ?? snapshots.first?.processes ?? [:]
        let verdict = signature.verdict
        guard verdict != .calm else {
            _ = GuardAttribution.owners(processes, roots: roots, kore: kore, memory: &memory, link: link)
            return []
        }
        let units = GuardAttribution.units(now: processes, then: then, roots: roots, kore: kore, memory: &memory, link: link)
        let margins: GuardMargins
        switch verdict {
        case .calm: return []
        case .notice(let m), .extreme(let m): margins = m
        }
        let systemGrowth = margins.growthPerMinute * Int64(thresholds.window) / 60
        let culprit = GuardAttribution.culprit(units, systemGrowth: systemGrowth, thresholds: thresholds)
        guard let culprit else {
            // Docker's VM growing: the containers are named, never stopped.
            let vm = processes.filter { Self.isDockerVM($0.name) }
            let vmGrowth = vm.reduce(Int64(0)) { sum, p in sum + p.footprint - (then[p.pid].map { $0.start == p.start ? $0.footprint : 0 } ?? 0) }
            if case .extreme = verdict, vmGrowth >= min(max(Int64(Double(systemGrowth) * thresholds.culpritShare), 1), thresholds.culpritBytes), !saidDocker {
                saidDocker = true
                return [.docker(margins)]
            }
            if case .extreme = verdict, !saidNotOurs {
                saidNotOurs = true
                return [.notOurs(margins)]
            }
            return []
        }
        switch verdict {
        case .calm: return []
        case .notice:
            guard !noticed.contains(culprit.owner) else { return [] }
            noticed.insert(culprit.owner)
            return [.notice(culprit, margins)]
        case .extreme:
            if let lastStop, reading.at - lastStop < thresholds.cooldown { return [] }
            lastStop = reading.at
            return [.stop(culprit, margins)]
        }
    }

    static func isDockerVM(_ name: String) -> Bool {
        name.hasPrefix("com.apple.Virtualization") || name.hasPrefix("com.docker") || name == "qemu-system-aarch64"
    }
}

/// The CLIs and shells Kore started, by identity: what the guard's attribution walks up to.
public final class GuardRoots: @unchecked Sendable {
    public static let shared = GuardRoots()
    private let lock = NSLock()
    private var roots: [Int32: (start: Double, owner: GuardOwner)] = [:]

    public init() {}

    /// A CLI started with `environment`: its owner's variable, if any, makes it a root.
    public func started(_ pid: Int32, environment: [String: String]?, start: Double?) {
        guard let environment, let owner = GuardOwner(environment: environment) else { return }
        register(pid, start: start, owner: owner)
    }

    public func register(_ pid: Int32, start: Double?, owner: GuardOwner) {
        guard pid > 1 else { return }
        lock.withLock { roots[pid] = (start ?? 0, owner) }
    }

    public func ended(_ pid: Int32) { lock.withLock { _ = roots.removeValue(forKey: pid) } }

    /// The owner of the nearest root at or above `pid` (itself, its parent, …), each matched by
    /// identity (`process`: a pid's parent and start time). What a caller on kore-host's agent
    /// socket runs under: a process that left its chat's tree (double-forked away) has none.
    public func owner(under pid: Int32, process: (Int32) -> (parent: Int32, start: Double)?) -> GuardOwner? {
        let snapshot = lock.withLock { roots }
        var at = pid
        for _ in 0..<64 where at > 1 {
            guard let found = process(at) else { return nil }
            if let r = snapshot[at], r.start == 0 || abs(r.start - found.start) < 1 { return r.owner }
            at = found.parent
        }
        return nil
    }

    /// `owner(under:)`, failing closed: `known` is false when `pid` or a process above it can't be
    /// read (gone, or past the walk's depth), so a caller whose parents can't be told is never
    /// taken for one outside every chat.
    public func lineage(under pid: Int32, process: (Int32) -> (parent: Int32, start: Double)?) -> (known: Bool, owner: GuardOwner?) {
        let snapshot = lock.withLock { roots }
        guard pid > 1 else { return (false, nil) }
        var at = pid
        for _ in 0..<64 {
            guard at > 1 else { return (true, nil) }
            guard let found = process(at) else { return (false, nil) }
            if let r = snapshot[at], r.start == 0 || abs(r.start - found.start) < 1 { return (true, r.owner) }
            at = found.parent
        }
        return (false, nil)
    }

    /// By identity; a root registered without its start time matches the live process's.
    public func identities(_ processes: [GuardProcess]) -> [GuardProcess.Identity: GuardOwner] {
        let snapshot = lock.withLock { roots }
        var out: [GuardProcess.Identity: GuardOwner] = [:]
        for p in processes {
            guard let r = snapshot[p.pid], r.start == 0 || abs(r.start - p.start) < 1 else { continue }
            out[p.identity] = r.owner
        }
        return out
    }
}

/// The lines Kore shows and tells the model. One plain line each.
public enum GuardLines {
    public static func gb(_ bytes: Int64) -> String {
        let g = Double(bytes) / 1_073_741_824
        return g >= 10 ? String(format: "%.0f GB", g) : String(format: "%.1f GB", g)
    }

    /// The command as the owner would say it: "swift build", "python3 train.py".
    public static func command(_ named: GuardProcess, arguments: [String]) -> String {
        var name = arguments.first.map { ($0 as NSString).lastPathComponent } ?? named.name
        if name.isEmpty { name = named.name }
        if name == "swift-build" { name = "swift build" } else if name == "swift-test" { name = "swift test" }
        let first = arguments.dropFirst().first { !$0.hasPrefix("-") && $0.count <= 40 }
        guard let first, name != "swift build", name != "swift test" else { return name }
        let word = (first as NSString).lastPathComponent
        return word.isEmpty ? name : "\(name) \(word)"
    }

    /// The chat's or terminal's line (and the log's).
    public static func stopped(_ command: String, unit: GuardUnit, margins: GuardMargins, on machine: String = mac) -> String {
        "\(stoppedLead)\(command)` (\(gb(unit.footprint)), growing \(gb(margins.growthPerMinute))/min): \(machine) was minutes from running out of memory."
    }

    public static func notice(_ command: String, margins: GuardMargins, on machine: String = mac) -> String {
        "\(machine.prefix(1).uppercased() + machine.dropFirst()) is running low on memory: `\(command)` here is growing \(gb(margins.growthPerMinute))/min."
    }

    /// What the model reads with the next message, so it doesn't run the same thing again.
    public static func modelNote(_ command: String, unit: GuardUnit, on machine: String = mac) -> String {
        "Kore stopped `\(command)` (it used \(gb(unit.footprint))) because \(machine) was about to run out of memory; don't run it again as it was."
    }

    public static let tabTip = tabTip(on: mac)
    public static func tabTip(on machine: String) -> String { "Stopped to keep \(machine) running" }

    /// Whose memory the lines speak of: the Mac's guard's; kore-host's says "the box".
    public static let mac = "the Mac"
    public static let box = "the box"
    /// How a stop's line starts (after "⚠ "): a box chat's line, read on the Mac, marks its tab.
    public static let stoppedLead = "Kore stopped `"
    public static func isStop(_ notice: String) -> Bool { notice.hasPrefix("⚠ " + stoppedLead) }
}

/// Where the guard reads the Mac and ends processes: the Mac itself (`DarwinGuardSystem`), or a
/// test's or storyline's made-up one.
public protocol GuardSystem: Sendable {
    func reading(at: Double) -> GuardReading
    func processes() -> [GuardProcess]
    /// A process's arguments (nil when they can't be read).
    func arguments(_ pid: Int32) -> [String]?
    /// The process a launchd job's process was started for (`devrun`'s caller), if any.
    func link(_ process: GuardProcess) -> Int32?
    /// Ends these processes by identity: SIGTERM, then SIGKILL `grace` later. Blocking.
    func end(_ processes: [GuardProcess.Identity], grace: Double)
}

/// A made-up Mac for storylines and tests: from second 0 memory is short and swap's room on the
/// disk falls `perMinute` GB a minute from `room` GB, while one command under `root` (`name`,
/// `arguments`) grows as fast. What the guard ends is recorded, never signalled.
public final class MadeUpGuardSystem: GuardSystem, @unchecked Sendable {
    public let root: GuardProcess
    public let shell: GuardProcess
    public let runaway: GuardProcess
    public let quiet: GuardProcess
    public let arguments: [String]
    public var room: Double
    public var perMinute: Double
    private let lock = NSLock()
    private var endedIDs: [GuardProcess.Identity] = []
    private var now: Double = 0

    public init(rootPID: Int32 = 990_001, name: String = "Python", arguments: [String] = ["python3", "train.py"], room: Double = 9, perMinute: Double = 1.5) {
        root = GuardProcess(pid: rootPID, ppid: 1, start: 1, name: "claude", footprint: 300 << 20, written: 0)
        shell = GuardProcess(pid: rootPID + 1, ppid: rootPID, start: 2, name: "zsh", footprint: 2 << 20, written: 0)
        runaway = GuardProcess(pid: rootPID + 2, ppid: rootPID + 1, start: 3, name: name, footprint: 600 << 20, written: 0)
        quiet = GuardProcess(pid: rootPID + 3, ppid: rootPID, start: 4, name: "tail", footprint: 1 << 20, written: 0)
        self.arguments = arguments
        self.room = room
        self.perMinute = perMinute
    }

    public var ended: [GuardProcess.Identity] { lock.withLock { endedIDs } }

    public func reading(at: Double) -> GuardReading {
        lock.withLock { now = at }
        let gb = Double(1 << 30)
        return GuardReading(at: at, pressure: 2, freePercent: 10, swapUsed: 0, compressed: 6 << 30,
                            diskFree: Int64((room - at / 60 * perMinute) * gb))
    }

    public func processes() -> [GuardProcess] {
        let at = lock.withLock { now }
        let gone = Set(ended.map(\.pid))
        var r = runaway
        r.footprint += Int64(at / 60 * perMinute * Double(1 << 30))
        return [root, shell, r, quiet].filter { !gone.contains($0.pid) }
    }

    public func arguments(_ pid: Int32) -> [String]? { pid == runaway.pid ? arguments : nil }
    public func link(_ process: GuardProcess) -> Int32? { nil }

    public func end(_ processes: [GuardProcess.Identity], grace: Double) { lock.withLock { endedIDs += processes } }
}
