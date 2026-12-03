import Foundation
import Testing

@testable import KoreCore

/// The signature on a Linux box, read through `GuardLinux` from a /proc written every 2 s of
/// made-up time: room is memory left before OOM (MemAvailable + SwapFree, or the cgroup's), not
/// the disk. On a box without swap, with small swap (mybox: 3.6 GB RAM, 2.1 GB swap) and under a
/// cgroup limit, a runaway is stopped before OOM; a heavy build that levels off is not.
@Suite("Resource guard: Linux signature")
struct GuardLinuxSignatureTests {
    struct Box {
        var ram: Int64
        var swap: Int64
        /// A memory cgroup's limit (the box's own RAM much larger).
        var cgroup: Int64?
    }

    static let gb: Int64 = 1 << 30
    static let mb: Int64 = 1 << 20
    static let mybox = Box(ram: 3_865_470_566, swap: 2_254_857_830)  // 3.6 GB, 2.1 GB

    /// Runs `used(t)` (bytes the box's work holds at t seconds) for `seconds`; returns when the
    /// guard first said extreme (held its confirm), when it first gave notice, and when OOM came
    /// (nothing left).
    func run(_ box: Box, seconds: Double, used: (Double) -> Int64) throws -> (extreme: Double?, notice: Double?, oom: Double?) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kore-guard-sig-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func put(_ path: String, _ text: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let total = box.cgroup == nil ? box.ram : 16 * Self.gb
        let limit = box.cgroup ?? box.ram
        if box.cgroup != nil {
            try put("proc/self/cgroup", "0::/kore-host.service\n")
            try put("sys/fs/cgroup/kore-host.service/memory.max", "\(limit)\n")
        }
        let linux = GuardLinux(root: root.path)
        var engine = GuardSignature(GuardThresholds(ram: limit))
        var extreme: Double?, notice: Double?, oom: Double?
        for t in stride(from: 0.0, through: seconds, by: 2) {
            let u = used(t)
            // Past RAM (a little kept for the kernel), the rest goes to swap; past both, OOM.
            let inRAM = min(u, limit - limit / 32)
            let swapped = max(0, u - inRAM)
            if oom == nil, u >= limit + box.swap { oom = t }
            let available = max(0, limit - inRAM)
            let some = Double(u) > Double(limit) * 0.8 ? 30.0 : 0.5
            let full = swapped > 0 ? 15.0 : 0
            try put("proc/pressure/memory", "some avg10=\(some) avg60=0 avg300=0 total=1\nfull avg10=\(full) avg60=0 avg300=0 total=1\n")
            if box.cgroup != nil {
                try put("proc/meminfo", "MemTotal: \(total / 1024) kB\nMemAvailable: \(14 * Self.gb / 1024) kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n")
                try put("sys/fs/cgroup/kore-host.service/memory.current", "\(min(u, limit))\n")
            } else {
                try put("proc/meminfo", "MemTotal: \(total / 1024) kB\nMemAvailable: \(available / 1024) kB\nSwapTotal: \(box.swap / 1024) kB\nSwapFree: \(max(0, box.swap - swapped) / 1024) kB\n")
            }
            engine.add(linux.reading(at: t))
            switch engine.verdict {
            case .extreme: if extreme == nil { extreme = t }; if notice == nil { notice = t }
            case .notice: if notice == nil { notice = t }
            case .calm: break
            }
            if oom != nil { break }
        }
        return (extreme, notice, oom)
    }

    /// Grows `perMinute` from `from`, without end.
    func runaway(from: Int64, perMinute: Int64) -> (Double) -> Int64 { { t in from + Int64(Double(perMinute) * t / 60) } }
    /// Grows `perMinute` from `from` to `to`, then holds (a build's link, a model loaded).
    func levelsOff(from: Int64, to: Int64, perMinute: Int64) -> (Double) -> Int64 { { t in min(to, from + Int64(Double(perMinute) * t / 60)) } }

    @Test func withoutSwapARunawayIsStoppedBeforeOOM() throws {
        let box = Box(ram: Self.mybox.ram, swap: 0)
        let r = try run(box, seconds: 900, used: runaway(from: Self.mybox.ram / 2, perMinute: 400 * Self.mb))
        let oom = try #require(r.oom)
        let stop = try #require(r.extreme, "never stopped; OOM at \(oom) s")
        #expect(stop < oom - 20, "stopped at \(stop) s, OOM at \(oom) s")
    }

    @Test func withSmallSwapARunawayIsStoppedBeforeOOM() throws {
        let r = try run(Self.mybox, seconds: 1200, used: runaway(from: Self.mybox.ram / 2, perMinute: 400 * Self.mb))
        let oom = try #require(r.oom)
        let stop = try #require(r.extreme, "never stopped; OOM at \(oom) s")
        let notice = try #require(r.notice)
        #expect(notice < stop && stop < oom - 60, "notice \(notice) s, stop \(stop) s, OOM \(oom) s")
    }

    @Test func underACgroupLimitARunawayIsStoppedBeforeItsOOM() throws {
        let box = Box(ram: 0, swap: 0, cgroup: 2 * Self.gb)
        let r = try run(box, seconds: 900, used: runaway(from: 800 * Self.mb, perMinute: 300 * Self.mb))
        let oom = try #require(r.oom)
        let stop = try #require(r.extreme, "never stopped; OOM at \(oom) s")
        #expect(stop < oom - 20, "stopped at \(stop) s, OOM at \(oom) s")
    }

    @Test func aHeavyBuildThatLevelsOffIsNeverStopped() throws {
        // To 80% without swap, 92% of RAM with small swap (pressured: a notice may come, no stop),
        // 80% of a cgroup: each then holds.
        let none = try run(Box(ram: Self.mybox.ram, swap: 0), seconds: 900,
                           used: levelsOff(from: 1_200 * Self.mb, to: Self.mybox.ram * 80 / 100, perMinute: 300 * Self.mb))
        #expect(none.extreme == nil && none.oom == nil)
        let small = try run(Self.mybox, seconds: 900,
                            used: levelsOff(from: 1_500 * Self.mb, to: Self.mybox.ram * 92 / 100, perMinute: 300 * Self.mb))
        #expect(small.extreme == nil && small.oom == nil)
        let cgroup = try run(Box(ram: 0, swap: 0, cgroup: 2 * Self.gb), seconds: 900,
                             used: levelsOff(from: 600 * Self.mb, to: 2 * Self.gb * 80 / 100, perMinute: 200 * Self.mb))
        #expect(cgroup.extreme == nil && cgroup.oom == nil)
    }

    @Test func swapNearlyFullIsAThrashWhateverItsSize() {
        // 1.9 of 2.1 GB swapped, still losing memory: extreme though RAM is the bigger number.
        var sig = GuardSignature(GuardThresholds(ram: Self.mybox.ram))
        for t in stride(from: 0.0, through: 90, by: 2) {
            let swapped = Int64(1_500 + t * 5) * Self.mb  // to 1.95 GB
            sig.add(GuardReading(at: t, pressure: 2, freePercent: 3, swapUsed: swapped, compressed: 0, diskFree: 50 * Self.gb,
                                 memoryLeft: Self.mybox.swap - swapped + 120 * Self.mb, swapTotal: Self.mybox.swap))
        }
        guard case .extreme = sig.verdict else { Issue.record("not extreme: \(sig.verdict)"); return }
        // The Mac's rule (swap past RAM) is untouched for readings without memoryLeft.
        #expect(GuardThresholds(ram: 16 * Self.gb).thrashSwap == 16 * Self.gb)
    }
}
