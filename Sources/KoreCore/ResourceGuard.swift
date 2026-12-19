import Foundation

public enum GuardOwner: Hashable, Sendable, CustomStringConvertible {
    case chat(String)
    case terminal(String)

    public static let chatVariable = "KORE_CHAT"
    static let terminalVariable = "KORE_TERMINAL"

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

public struct GuardReading: Sendable, Equatable {
    public var at: Double
    public var pressure: Int
    var freePercent: Int
    var swapUsed: Int64
    public var compressed: Int64
    var diskFree: Int64
    var memoryLeft: Int64?
    var swapTotal: Int64?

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

    public var pressured: Bool { pressure >= 2 || freePercent < 20 }
}

public struct GuardProcess: Sendable, Hashable {
    public var pid: Int32
    public var ppid: Int32
    public var start: Double
    public var name: String
    public var footprint: Int64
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

public struct GuardThresholds: Sendable, Equatable {
    public var ram: Int64
    var sustain: Double = 30
    public var window: Double = 60
    var growthPerMinute: Int64
    var stopWithin: Double = 180
    var noticeWithin: Double = 480
    public var reserve: Int64 = 2 << 30
    var culpritShare: Double = 1.0 / 3
    var culpritBytes: Int64
    public var cooldown: Double = 15
    public var confirm: Double = 10
    var thrashSwap: Int64
    var memoryReserve: Int64
    var thrashSwapShare: Double = 0.9
    var linuxWindow: Double = 30
    var linuxSustain: Double = 4
    var linuxConfirm: Double = 4
    var floorSeconds: Double = 20

    func stopFloor(_ m: GuardMargins) -> Int64 {
        max(memoryReserve, Int64(floorSeconds * Double(max(m.growthPerMinute, m.recentPerMinute, 0)) / 60))
    }
    public var killGrace: Double = 3

    public init(ram: Int64) {
        self.ram = ram
        growthPerMinute = ram / 16
        culpritBytes = ram / 8
        thrashSwap = ram
        memoryReserve = max(ram / 32, 64 << 20)
    }
}

public enum GuardCause: String, Sendable {
    case memory
    case disk
}

public struct GuardMargins: Sendable, Equatable, CustomStringConvertible {
    static func bytes(_ value: Double) -> Int64 {
        value.isFinite ? Int64(min(max(value, -9e18), 9e18)) : 0
    }

    var pressuredFor: Double
    var growthPerMinute: Int64
    var recentPerMinute: Int64
    var secondsLeft: Double?
    var swapUsed: Int64
    var diskFree: Int64
    var memoryLeft: Int64? = nil
    var swapTotal: Int64? = nil
    var stalledFor: Double? = nil
    var cause: GuardCause = .memory
    var diskPerMinute: Int64 = 0
    var diskRecentPerMinute: Int64 = 0
    var diskSecondsLeft: Double? = nil
    var pressure = 0
    var freePercent = 0

    public var description: String {
        let gb = { (b: Int64) in String(format: "%.2f", Double(b) / 1_073_741_824) }
        return "pressured=\(Int(pressuredFor))s growth=\(gb(growthPerMinute))GB/min recent=\(gb(recentPerMinute))GB/min "
            + "left=\(secondsLeft.map { "\(Int($0))s" } ?? "-") swap=\(gb(swapUsed))GB disk=\(gb(diskFree))GB"
            + (memoryLeft.map { " memoryLeft=\(gb($0))GB swapTotal=\(gb(swapTotal ?? 0))GB stalled=\(Int(stalledFor ?? 0))s" } ?? "")
    }
}

public enum GuardVerdict: Sendable, Equatable {
    case calm
    case notice(GuardMargins)
    case extreme(GuardMargins)
}

public struct GuardSignature: Sendable {
    public let thresholds: GuardThresholds
    private var readings: [GuardReading] = []
    private var pressuredSince: Double?
    private var stalledSince: Double?
    private var underFloor = false
    private var noticeSince: Double?
    private var extremeSince: Double?
    private var cause: GuardCause = .memory

    public init(_ thresholds: GuardThresholds) { self.thresholds = thresholds }

    private var linux: Bool { readings.last?.memoryLeft != nil }
    var window: Double { linux ? thresholds.linuxWindow : thresholds.window }
    private var sustain: Double { linux ? thresholds.linuxSustain : thresholds.sustain }
    private var confirm: Double { linux ? thresholds.linuxConfirm : thresholds.confirm }

    public mutating func add(_ r: GuardReading) {
        readings.append(r)
        let keep = r.at - window - 10
        readings.removeAll { $0.at < keep }
        let runningOut = r.memoryLeft != nil && (margins?.secondsLeft).map { $0 < thresholds.noticeWithin } == true
        if r.pressured || runningOut { if pressuredSince == nil { pressuredSince = r.at } } else { pressuredSince = nil }
        if r.memoryLeft != nil, r.pressure >= 2 { if stalledSince == nil { stalledSince = r.at } } else { stalledSince = nil }
        let verdict = raw
        underFloor = false
        if case .extreme(let m) = verdict, let left = m.memoryLeft, left < thresholds.stopFloor(m) { underFloor = true }
        switch verdict {
        case .calm: noticeSince = nil; extremeSince = nil
        case .notice(let m): if noticeSince == nil { noticeSince = r.at }; extremeSince = nil; cause = m.cause
        case .extreme: if noticeSince == nil { noticeSince = r.at }; if extremeSince == nil { extremeSince = r.at }; cause = .memory
        }
    }

    public mutating func reset() {
        readings = []
        pressuredSince = nil
        stalledSince = nil
        underFloor = false
        noticeSince = nil
        extremeSince = nil
        cause = .memory
    }

    public var margins: GuardMargins? {
        guard let now = readings.last else { return nil }
        let t = thresholds
        let window = window
        guard let then = readings.last(where: { $0.at <= now.at - window + 2 }), now.at - then.at >= window - 2 else { return nil }
        let recentFrom = readings.last(where: { $0.at <= now.at - window / 3 + 1 }) ?? then
        if let left = now.memoryLeft, let leftThen = then.memoryLeft {
            func perMinute(_ a: GuardReading, _ b: GuardReading) -> Int64 {
                guard b.at > a.at, let x = a.memoryLeft, let y = b.memoryLeft else { return 0 }
                return GuardMargins.bytes(Double(x - y) * 60 / (b.at - a.at))
            }
            let using = Double(leftThen - left) / (now.at - then.at)
            return GuardMargins(
                pressuredFor: pressuredSince.map { now.at - $0 } ?? 0, growthPerMinute: perMinute(then, now),
                recentPerMinute: perMinute(recentFrom, now),
                secondsLeft: using > 0 ? max(0, Double(left - t.memoryReserve) / using) : nil, swapUsed: now.swapUsed,
                diskFree: now.diskFree, memoryLeft: left, swapTotal: now.swapTotal,
                stalledFor: stalledSince.map { now.at - $0 } ?? 0, pressure: now.pressure, freePercent: now.freePercent)
        }
        func perMinute(_ a: GuardReading, _ b: GuardReading) -> (memory: Int64, disk: Int64) {
            let seconds = b.at - a.at
            guard seconds > 0 else { return (0, 0) }
            let swap = (b.swapUsed + b.compressed) - (a.swapUsed + a.compressed)
            return (GuardMargins.bytes(Double(swap) * 60 / seconds), GuardMargins.bytes(Double(a.diskFree - b.diskFree) * 60 / seconds))
        }
        let all = perMinute(then, now)
        let recent = perMinute(recentFrom, now)
        let memoryPerSecond = Double(all.memory) / 60
        let diskPerSecond = Double(all.disk) / 60
        let room = Double(now.diskFree - t.reserve)
        return GuardMargins(
            pressuredFor: pressuredSince.map { now.at - $0 } ?? 0, growthPerMinute: all.memory,
            recentPerMinute: recent.memory,
            secondsLeft: memoryPerSecond > 0 ? max(0, room / max(memoryPerSecond, diskPerSecond)) : nil, swapUsed: now.swapUsed,
            diskFree: now.diskFree, diskPerMinute: all.disk, diskRecentPerMinute: recent.disk,
            diskSecondsLeft: diskPerSecond > 0 ? max(0, room / diskPerSecond) : nil, pressure: now.pressure, freePercent: now.freePercent)
    }

    public var verdict: GuardVerdict {
        guard let now = readings.last?.at, var m = margins else { return .calm }
        if underFloor { return .extreme(m) }
        if let since = extremeSince, now - since >= confirm { return .extreme(m) }
        m.cause = cause
        if let since = noticeSince, now - since >= confirm { return .notice(m) }
        return .calm
    }

    private var raw: GuardVerdict {
        guard let m = margins else { return .calm }
        let t = thresholds
        if let left = m.memoryLeft {
            guard m.growthPerMinute >= t.growthPerMinute, m.recentPerMinute >= t.growthPerMinute / 2 else { return .calm }
            if left < t.stopFloor(m) { return .extreme(m) }
            if (m.stalledFor ?? 0) >= sustain {
                if let s = m.secondsLeft, s < t.stopWithin { return .extreme(m) }
                if let total = m.swapTotal, total > 0, Double(m.swapUsed) >= Double(total) * t.thrashSwapShare { return .extreme(m) }
            }
            if m.pressuredFor >= sustain, let s = m.secondsLeft, s < t.noticeWithin { return .notice(m) }
            return .calm
        }
        guard m.pressuredFor >= sustain else { return .calm }
        if m.growthPerMinute >= t.growthPerMinute, m.recentPerMinute >= t.growthPerMinute / 2 {
            if let left = m.secondsLeft, left < t.stopWithin { return .extreme(m) }
            if m.swapUsed > t.thrashSwap { return .extreme(m) }
            if let left = m.secondsLeft, left < t.noticeWithin { return .notice(m) }
        }
        if m.diskPerMinute >= t.growthPerMinute, m.diskRecentPerMinute >= t.growthPerMinute / 2, let left = m.diskSecondsLeft, left < t.noticeWithin {
            var disk = m
            disk.cause = .disk
            return .notice(disk)
        }
        return .calm
    }
}

public struct GuardUnit: Sendable, Equatable {
    public var owner: GuardOwner
    public var top: GuardProcess.Identity
    public var members: [GuardProcess.Identity]
    public var isRoot: Bool
    public var footprint: Int64
    var growth: Int64
    var grew: Int64 = 0
    var wrote: Int64 = 0
    var grower: GuardProcess
    public var named: GuardProcess
}

public enum GuardAttribution {
    public struct Owned: Sendable, Equatable {
        public var owner: GuardOwner
        public var top: GuardProcess.Identity
        public var isRoot: Bool
        public init(owner: GuardOwner, top: GuardProcess.Identity, isRoot: Bool) {
            self.owner = owner
            self.top = top
            self.isRoot = isRoot
        }
    }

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
        memory: inout [GuardProcess.Identity: Owned], link: (GuardProcess) -> Int32?, by cause: GuardCause = .memory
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
            var (growth, grew, wrote): (Int64, Int64, Int64) = (0, 0, 0)
            var grower = members[0]
            var growerBy: Int64 = .min
            for m in members {
                let before = then[m.pid].flatMap { $0.start == m.start ? $0 : nil }
                let footprint = m.footprint - (before?.footprint ?? 0)
                let written = m.written - (before?.written ?? 0)
                let by = cause == .disk ? written : footprint
                grew += footprint
                wrote += written
                growth += by
                if by > growerBy { growerBy = by; grower = m }
            }
            return GuardUnit(owner: o.owner, top: top.identity, members: members.map(\.identity), isRoot: o.isRoot,
                             footprint: members.reduce(0) { $0 + $1.footprint }, growth: growth, grew: grew, wrote: wrote, grower: grower,
                             named: named(from: top, to: grower, byPID))
        }
        .sorted { $0.growth > $1.growth }
    }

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

    static func culprit(_ units: [GuardUnit], systemGrowth: Int64, thresholds: GuardThresholds) -> GuardUnit? {
        guard let top = units.first, top.growth > 0 else { return nil }
        let share = Int64(Double(max(systemGrowth, 0)) * thresholds.culpritShare)
        return top.growth >= min(max(share, 1), thresholds.culpritBytes) ? top : nil
    }
}

public enum GuardAction: Sendable, Equatable {
    case notice(GuardUnit, GuardMargins)
    case stop(GuardUnit, GuardMargins)
    case docker(GuardMargins)
    case notOurs(GuardMargins)
}

public struct GuardEngine: Sendable {
    public let thresholds: GuardThresholds
    public private(set) var signature: GuardSignature
    private var snapshots: [(at: Double, processes: [Int32: GuardProcess])] = []
    private var noticed: Set<String> = []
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

    public mutating func tick(
        _ reading: GuardReading, processes: [GuardProcess]?, roots: [GuardProcess.Identity: GuardOwner], kore: Int32,
        link: (GuardProcess) -> Int32? = { _ in nil }
    ) -> [GuardAction] {
        signature.add(reading)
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
        let window = signature.window
        snapshots.removeAll { $0.at < reading.at - window - 10 }
        let then = snapshots.last(where: { $0.at <= reading.at - window + 2 })?.processes ?? snapshots.first?.processes ?? [:]
        let verdict = signature.verdict
        guard verdict != .calm else {
            _ = GuardAttribution.owners(processes, roots: roots, kore: kore, memory: &memory, link: link)
            return []
        }
        let margins: GuardMargins
        switch verdict {
        case .calm: return []
        case .notice(let m), .extreme(let m): margins = m
        }
        let units = GuardAttribution.units(now: processes, then: then, roots: roots, kore: kore, memory: &memory, link: link, by: margins.cause)
        let rate = margins.cause == .disk ? margins.diskPerMinute : margins.growthPerMinute
        let systemGrowth = rate * Int64(window) / 60
        let culprit = GuardAttribution.culprit(units, systemGrowth: systemGrowth, thresholds: thresholds)
        guard let culprit else {
            guard margins.cause == .memory else { return [] }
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
            guard noticed.insert("\(culprit.owner)|\(margins.cause)").inserted else { return [] }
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

public final class GuardRoots: @unchecked Sendable {
    public static let shared = GuardRoots()
    private let lock = NSLock()
    private var roots: [Int32: (start: Double, owner: GuardOwner)] = [:]

    public init() {}

    public func started(_ pid: Int32, environment: [String: String]?, start: Double?) {
        guard let environment, let owner = GuardOwner(environment: environment) else { return }
        register(pid, start: start, owner: owner)
    }

    public func register(_ pid: Int32, start: Double?, owner: GuardOwner) {
        guard pid > 1 else { return }
        lock.withLock { roots[pid] = (start ?? 0, owner) }
    }

    public func ended(_ pid: Int32) { lock.withLock { _ = roots.removeValue(forKey: pid) } }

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

public enum GuardLines {
    public static func gb(_ bytes: Int64) -> String {
        let g = Double(bytes) / 1_073_741_824
        return g >= 10 ? String(format: "%.0f GB", g) : String(format: "%.1f GB", g)
    }

    public static func command(_ named: GuardProcess, arguments: [String]) -> String {
        var name = arguments.first.map { ($0 as NSString).lastPathComponent } ?? named.name
        if name.isEmpty { name = named.name }
        if name == "swift-build" { name = "swift build" } else if name == "swift-test" { name = "swift test" }
        let first = arguments.dropFirst().first { !$0.hasPrefix("-") && $0.count <= 40 }
        guard let first, name != "swift build", name != "swift test" else { return name }
        let word = (first as NSString).lastPathComponent
        return word.isEmpty ? name : "\(name) \(word)"
    }

    public static func stopped(_ command: String, unit: GuardUnit, margins: GuardMargins, on machine: String = mac) -> String {
        "\(stoppedLead)\(command)` (\(gb(unit.footprint)), growing \(gb(margins.growthPerMinute))/min): \(machine) was minutes from running out of memory."
    }

    public static func notice(_ command: String, margins: GuardMargins, on machine: String = mac) -> String {
        let machine = machine.prefix(1).uppercased() + machine.dropFirst()
        if margins.cause == .disk { return "\(machine) is running low on disk: `\(command)` here is writing \(gb(margins.diskPerMinute))/min." }
        return "\(machine) is running low on memory: `\(command)` here is growing \(gb(margins.growthPerMinute))/min."
    }

    public static func logFields(_ unit: GuardUnit, _ m: GuardMargins, command: String, report: Bool = false) -> KeyValuePairs<String, String?> {
        let mb = { (b: Int64) in String(b >> 20) }
        return ["owner": "\(unit.owner)", "command": command, "cause": m.cause.rawValue, "pids": String(unit.members.count),
                "footprint_mb": mb(unit.footprint), "grew_mb": mb(unit.grew), "wrote_mb": mb(unit.wrote),
                "rate_mb": mb(m.growthPerMinute), "disk_rate_mb": mb(m.diskPerMinute),
                "left_s": m.secondsLeft.map { String(Int($0)) }, "disk_left_s": m.diskSecondsLeft.map { String(Int($0)) },
                "pressured_s": String(Int(m.pressuredFor)), "pressure": String(m.pressure), "free_pct": String(m.freePercent),
                "disk_mb": mb(m.diskFree), "swap_mb": mb(m.swapUsed), "mem_left_mb": m.memoryLeft.map(mb), "report": report ? "yes" : nil]
    }

    public static func modelNote(_ command: String, unit: GuardUnit, on machine: String = mac) -> String {
        "Kore stopped `\(command)` (it used \(gb(unit.footprint))) because \(machine) was about to run out of memory; don't run it again as it was."
    }

    public static let tabTip = tabTip(on: mac)
    public static func tabTip(on machine: String) -> String { "Stopped to keep \(machine) running" }

    public static let mac = "the Mac"
    public static let box = "the box"
    static let stoppedLead = "Kore stopped `"
    public static func isStop(_ notice: String) -> Bool { notice.hasPrefix("⚠ " + stoppedLead) }
}

public protocol GuardSystem: Sendable {
    func reading(at: Double) -> GuardReading
    func processes() -> [GuardProcess]
    func arguments(_ pid: Int32) -> [String]?
    func link(_ process: GuardProcess) -> Int32?
    func end(_ processes: [GuardProcess.Identity], grace: Double)
}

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
        return GuardReading(at: at, pressure: 2, freePercent: 10, swapUsed: Int64(at / 60 * perMinute * gb), compressed: 6 << 30,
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
