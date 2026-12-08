import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The resource guard's view of a Linux box (kore-host guards its own box): /proc and the memory
/// cgroup, no root. Plain text reads under `root` ("/" on a box; a fixture folder in tests), so it
/// builds and is tested on the Mac too.
///
/// - pressure: PSI (/proc/pressure/memory): `full avg10` ≥ 10 → 4 (critical), `some avg10` ≥ 10
///   → 2 (warning), else 1. No PSI (old kernels): from free memory alone.
/// - free: MemAvailable of MemTotal, or of the cgroup's memory.max when that's lower.
/// - swap: SwapTotal − SwapFree; compressed: zswap isn't readable unprivileged, so 0.
/// - memory left (the signature's room on Linux): MemAvailable + SwapFree, or the cgroup's
///   max − current when lower; swap is fixed there, so the disk isn't its room.
/// - processes: this user's, from /proc/<pid>/stat, status (VmRSS + VmSwap), io (write_bytes).
public struct GuardLinux: Sendable {
    public let root: String
    public init(root: String = "/") { self.root = root }

    private func path(_ p: String) -> String { (root as NSString).appendingPathComponent(p) }
    private func text(_ p: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path(p)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Memory

    /// "Key:   123 kB" lines, in bytes.
    static func meminfo(_ text: String) -> [String: Int64] {
        var out: [String: Int64] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == ":" || $0 == " " })
            guard parts.count >= 2, let v = Int64(parts[1]) else { continue }
            out[String(parts[0])] = parts.count > 2 && parts[2] == "kB" ? v * 1024 : v
        }
        return out
    }

    /// PSI's `some`/`full` avg10, as the Mac's pressure levels (1, 2, 4); nil without PSI.
    static func pressure(_ psi: String) -> Int? {
        var some = 0.0, full = 0.0, seen = false
        for line in psi.split(separator: "\n") {
            guard let avg = line.split(separator: " ").first(where: { $0.hasPrefix("avg10=") }).flatMap({ Double($0.dropFirst(6)) }) else { continue }
            seen = true
            if line.hasPrefix("some") { some = avg } else if line.hasPrefix("full") { full = avg }
        }
        guard seen else { return nil }
        return full >= 10 ? 4 : some >= 10 ? 2 : 1
    }

    /// This process's memory cgroup (v2): its limit and use, when it has a limit.
    private var cgroupDir: String? {
        text("proc/self/cgroup")?.split(separator: "\n").first(where: { $0.hasPrefix("0::") }).map { "sys/fs/cgroup" + $0.dropFirst(3) }
    }

    func cgroup() -> (max: Int64, current: Int64)? {
        guard let dir = cgroupDir else { return nil }
        guard let max = text(dir + "/memory.max").flatMap({ Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
              let current = text(dir + "/memory.current").flatMap({ Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return nil }
        return (max, current)
    }

    /// The memory the box's chats may use: RAM, or the cgroup's limit when lower.
    public var ram: Int64 {
        let total = text("proc/meminfo").map(Self.meminfo)?["MemTotal"] ?? 0
        if let cg = cgroup(), cg.max > 0, total == 0 || cg.max < total { return cg.max }
        return total > 0 ? total : 4 << 30
    }

    public func reading(at: Double) -> GuardReading {
        let mem = text("proc/meminfo").map(Self.meminfo) ?? [:]
        let total = max(mem["MemTotal"] ?? 0, 1)
        let available = mem["MemAvailable"] ?? total
        var free = Int(Double(available) / Double(total) * 100)
        // Memory left before OOM: what's available plus swap's room, or the cgroup's room.
        var left = available + (mem["SwapFree"] ?? 0)
        if let cg = cgroup(), cg.max > 0, cg.max < total {
            let room = max(cg.max - cg.current, 0)
            free = min(free, Int(Double(room) / Double(cg.max) * 100))
            left = min(left, room)
        }
        // The box's PSI, or its cgroup's own (a tight limit stalls the cgroup, not the box).
        let pressure = max(text("proc/pressure/memory").flatMap(Self.pressure) ?? 1,
                           cgroupDir.flatMap { text($0 + "/memory.pressure") }.flatMap(Self.pressure) ?? 1)
        let swapTotal = mem["SwapTotal"] ?? 0
        let swap = max(swapTotal - (mem["SwapFree"] ?? 0), 0)
        let disk = (try? FileManager.default.attributesOfFileSystem(forPath: root))?[.systemFreeSize] as? NSNumber
        return GuardReading(at: at, pressure: pressure, freePercent: free, swapUsed: swap, compressed: 0,
                            diskFree: disk?.int64Value ?? Int64.max, memoryLeft: left, swapTotal: swapTotal)
    }

    // MARK: Processes

    /// /proc/<pid>/stat after the name: state, ppid, … starttime (clock ticks after boot).
    static func stat(_ text: String) -> (name: String, state: Character, ppid: Int32, ticks: Double)? {
        guard let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")") else { return nil }
        let name = String(text[text.index(after: open)..<close])
        let rest = text[text.index(after: close)...].split(separator: " ")
        guard rest.count > 19, let state = rest[0].first, let ppid = Int32(rest[1]), let ticks = Double(rest[19]) else { return nil }
        return (name, state, ppid, ticks)
    }

    private var bootTime: Double {
        text("proc/stat")?.split(separator: "\n").first { $0.hasPrefix("btime ") }.flatMap { Double($0.dropFirst(6)) } ?? 0
    }

    static let ticksPerSecond: Double = {
        let hz = sysconf(Int32(_SC_CLK_TCK))
        return hz > 0 ? Double(hz) : 100
    }()

    /// What a chat's CLI gets as its `oom_score_adj` (F15): above kore-host's 0, so when the box
    /// runs out of memory the kernel (or earlyoom, which reads the same badness) takes a CLI
    /// before kore-host. Raising it needs no privilege; lowering it would.
    public static let cliOOMScore = 500

    /// Makes `pid` the OOM killer's first pick over kore-host: whether it was written.
    @discardableResult
    public func preferKilled(_ pid: Int32, score: Int = GuardLinux.cliOOMScore) -> Bool {
        // Written in place: /proc takes no temporary file and rename.
        guard let handle = FileHandle(forWritingAtPath: path("proc/\(pid)/oom_score_adj")) else { return false }
        defer { try? handle.close() }
        return (try? handle.write(contentsOf: Data("\(score)\n".utf8))) != nil
    }

    public func start(_ pid: Int32) -> Double? {
        guard let s = text("proc/\(pid)/stat").flatMap(Self.stat), s.state != "Z" else { return nil }
        return bootTime + s.ticks / Self.ticksPerSecond
    }

    public func parent(_ pid: Int32) -> Int32? {
        guard let s = text("proc/\(pid)/stat").flatMap(Self.stat), s.state != "Z" else { return nil }
        return s.ppid
    }

    /// This user's processes (others' aren't the box chats' and can't be read anyway).
    public func processes(uid: UInt32 = getuid()) -> [GuardProcess] {
        let boot = bootTime
        let pids = ((try? FileManager.default.contentsOfDirectory(atPath: path("proc"))) ?? []).compactMap(Int32.init)
        var out: [GuardProcess] = []
        out.reserveCapacity(pids.count)
        for pid in pids where pid > 1 {
            guard let s = text("proc/\(pid)/stat").flatMap(Self.stat), s.state != "Z",
                  let status = text("proc/\(pid)/status") else { continue }
            var owner: UInt32?
            var rss: Int64 = 0, swap: Int64 = 0
            for line in status.split(separator: "\n") {
                let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard f.count >= 2 else { continue }
                switch f[0] {
                case "Uid:": owner = UInt32(f[1])
                case "VmRSS:": rss = (Int64(f[1]) ?? 0) * 1024
                case "VmSwap:": swap = (Int64(f[1]) ?? 0) * 1024
                default: break
                }
            }
            guard owner == uid else { continue }
            let written = text("proc/\(pid)/io")?.split(separator: "\n").first { $0.hasPrefix("write_bytes:") }
                .flatMap { Int64($0.split(separator: " ").last ?? "") } ?? 0
            out.append(GuardProcess(pid: pid, ppid: s.ppid, start: boot + s.ticks / Self.ticksPerSecond, name: s.name,
                                    footprint: rss + swap, written: written))
        }
        return out
    }

    public func arguments(_ pid: Int32) -> [String]? {
        guard let data = FileManager.default.contents(atPath: path("proc/\(pid)/cmdline")), !data.isEmpty else { return nil }
        return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// SIGTERM, then SIGKILL `grace` later, each only while the process is still the one it was.
    @discardableResult
    public func end(_ processes: [GuardProcess.Identity], grace: Double) -> (terminated: Int, killed: Int) {
        func same(_ p: GuardProcess.Identity) -> Bool { start(p.pid).map { abs($0 - p.start) < 0.05 } ?? false }
        let live = processes.filter { $0.pid > 1 && $0.pid != getpid() && same($0) }
        for p in live { kill(p.pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(grace)
        var left = live
        while !left.isEmpty, Date() < deadline {
            usleep(100_000)
            left = left.filter(same)
        }
        let stubborn = left.filter(same)
        for p in stubborn { kill(p.pid, SIGKILL) }
        return (live.count, stubborn.count)
    }

    /// The pids under `top` in `table`, top first.
    public static func subtree(_ top: GuardProcess.Identity, in table: [GuardProcess]) -> [GuardProcess.Identity] {
        let children = Dictionary(grouping: table, by: \.ppid)
        var out: [GuardProcess.Identity] = [top]
        var queue = [top.pid]
        var seen: Set<Int32> = [top.pid]
        while let pid = queue.popLast() {
            for c in children[pid] ?? [] where seen.insert(c.pid).inserted {
                out.append(c.identity)
                queue.append(c.pid)
            }
        }
        return out
    }
}

/// A Linux box, as the guard's `GuardSystem` (kore-host's own).
public struct LinuxGuardSystem: GuardSystem {
    public let linux: GuardLinux
    public init(root: String = "/") { linux = GuardLinux(root: root) }
    public func reading(at: Double) -> GuardReading { linux.reading(at: at) }
    public func processes() -> [GuardProcess] { linux.processes() }
    public func arguments(_ pid: Int32) -> [String]? { linux.arguments(pid) }
    public func link(_ process: GuardProcess) -> Int32? { nil }
    public func end(_ processes: [GuardProcess.Identity], grace: Double) { linux.end(processes, grace: grace) }
}

/// This machine's guard readers: Darwin's on a Mac, Linux's on a box.
public enum GuardHere {
    /// A live process's parent and start time.
    public static func process(_ pid: Int32) -> (parent: Int32, start: Double)? {
        #if canImport(Darwin)
        guard let start = GuardDarwin.start(pid), let parent = GuardDarwin.parent(pid) else { return nil }
        return (parent, start)
        #else
        let linux = GuardLinux()
        guard let start = linux.start(pid), let parent = linux.parent(pid) else { return nil }
        return (parent, start)
        #endif
    }

    public static func start(_ pid: Int32) -> Double? {
        #if canImport(Darwin)
        GuardDarwin.start(pid)
        #else
        GuardLinux().start(pid)
        #endif
    }
}
