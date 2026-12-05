#if canImport(Darwin)
import Darwin
import Foundation

/// The resource guard's view of this Mac: no root, no Keychain, nothing that wakes the Mac by
/// itself. The readings are a few sysctls and one statfs (microseconds); the process table is
/// read only while memory is short.
public enum GuardDarwin {
    /// This Mac's memory.
    public static let ram: Int64 = {
        var v: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        return sysctlbyname("hw.memsize", &v, &size, nil, 0) == 0 ? Int64(v) : 16 << 30
    }()

    /// The volume swap files live on (its container's free space is swap's room).
    static let swapVolume = FileManager.default.fileExists(atPath: "/System/Volumes/VM") ? "/System/Volumes/VM" : "/"

    public static func reading(at: Double) -> GuardReading {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let swapUsed = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 ? Int64(swap.xsu_used) : 0
        var fs = statfs()
        let free = statfs(swapVolume, &fs) == 0 ? Int64(fs.f_bavail) * Int64(fs.f_bsize) : Int64.max
        return GuardReading(at: at, pressure: int32("kern.memorystatus_vm_pressure_level") ?? 1,
                            freePercent: int32("kern.memorystatus_level") ?? 100, swapUsed: swapUsed,
                            compressed: int64("vm.compressor_bytes_used") ?? 0, diskFree: free)
    }

    static func int32(_ name: String) -> Int? {
        var v: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &v, &size, nil, 0) == 0 ? Int(v) : nil
    }

    static func int64(_ name: String) -> Int64? {
        var v: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        return sysctlbyname(name, &v, &size, nil, 0) == 0 ? Int64(truncatingIfNeeded: v) : nil
    }

    /// This user's processes (others' can't be read, and Kore never touches them anyway).
    public static func processes() -> [GuardProcess] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard n > 0 else { return [] }
        let uid = getuid()
        var out: [GuardProcess] = []
        out.reserveCapacity(Int(n))
        for pid in pids.prefix(Int(n)) where pid > 1 {
            var info = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize, info.pbi_uid == uid, info.pbi_status != SZOMB else { continue }
            var usage = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) == 0 }
            }
            guard ok else { continue }
            let name = withUnsafeBytes(of: info.pbi_name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            let comm = withUnsafeBytes(of: info.pbi_comm) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
            out.append(GuardProcess(
                pid: pid, ppid: Int32(info.pbi_ppid),
                start: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6,
                name: name.isEmpty ? comm : name, footprint: Int64(usage.ri_phys_footprint),
                written: Int64(usage.ri_diskio_byteswritten)))
        }
        return out
    }

    /// A process's parent, or nil when it's gone.
    public static func parent(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != SZOMB else { return nil }
        return Int32(info.pbi_ppid)
    }

    /// A process's start time (seconds since 1970), or nil when it's gone.
    public static func start(_ pid: Int32) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != SZOMB else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
    }

    /// A process's arguments as it started (KERN_PROCARGS2; same user only). macOS 27 leaves the
    /// environment out, even for one's own processes.
    public static func arguments(_ pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        var parts = buffer[4..<size].split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        guard !parts.isEmpty else { return nil }
        parts.removeFirst()  // the executable's path
        return Array(parts.prefix(argc))
    }

    /// A `devrun` job's caller (scripts/devrun.c): the job's own process runs `devrun --inner
    /// <dir>` under launchd, and <dir>/meta's fifth entry is the pid of the process that asked
    /// for it, which is in a chat's tree. Only processes named so are read.
    public static func devrunCaller(_ process: GuardProcess) -> Int32? {
        guard process.name.hasSuffix("devrun"), let args = arguments(process.pid), args.count >= 3, args[1] == "--inner",
              let data = FileManager.default.contents(atPath: args[2] + "/meta") else { return nil }
        let fields = data.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count > 4, let pid = Int32(String(decoding: fields[4], as: UTF8.self)), pid > 1 else { return nil }
        return pid
    }

    /// Ends these processes, each only while it's still the process it was (pid and start time):
    /// SIGTERM to all, then SIGKILL `grace` seconds later to what's left. Returns once done; call
    /// it off the main thread.
    @discardableResult
    public static func end(_ processes: [GuardProcess.Identity], grace: Double) -> (terminated: Int, killed: Int) {
        func same(_ p: GuardProcess.Identity) -> Bool { start(p.pid).map { abs($0 - p.start) < 0.001 } ?? false }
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

    /// The pids under `top` (its descendants) in `table`, top first.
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
#endif

#if canImport(Darwin)
public struct DarwinGuardSystem: GuardSystem {
    public init() {}
    public func reading(at: Double) -> GuardReading { GuardDarwin.reading(at: at) }
    public func processes() -> [GuardProcess] { GuardDarwin.processes() }
    public func arguments(_ pid: Int32) -> [String]? { GuardDarwin.arguments(pid) }
    public func link(_ process: GuardProcess) -> Int32? { GuardDarwin.devrunCaller(process) }
    public func end(_ processes: [GuardProcess.Identity], grace: Double) { GuardDarwin.end(processes, grace: grace) }
}
#endif
