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
            // Reclaim stalls (PSI some) near the edge: a box past 90% of RAM or swapping, a cgroup
            // past 85% of its limit. Below that, page cache gives way without stalling.
            let edge = box.cgroup == nil ? 0.9 : 0.85
            let some = Double(u) > Double(limit) * edge || swapped > 0 ? 30.0 : 0.5
            let full = swapped > 0 ? 15.0 : 0
            let psi = "some avg10=\(some) avg60=0 avg300=0 total=1\nfull avg10=\(full) avg60=0 avg300=0 total=1\n"
            if box.cgroup != nil {
                // A tight cgroup stalls itself, not the box: the box's PSI stays idle.
                try put("proc/pressure/memory", "some avg10=0.00 avg60=0 avg300=0 total=1\nfull avg10=0.00 avg60=0 avg300=0 total=1\n")
                try put("sys/fs/cgroup/kore-host.service/memory.pressure", psi)
            } else {
                try put("proc/pressure/memory", psi)
            }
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

    @Test func aFastRunawayInATight1GBCgroupIsStoppedBeforeTheKernelsOOM() throws {
        // 600 MB a minute from 100 MB: the cgroup's OOM in about 90 s; the box's PSI idle, the
        // cgroup's own showing the stall near its limit.
        let box = Box(ram: 0, swap: 0, cgroup: Self.gb)
        let r = try run(box, seconds: 300, used: runaway(from: 100 * Self.mb, perMinute: 600 * Self.mb))
        let oom = try #require(r.oom)
        let stop = try #require(r.extreme, "never stopped; OOM at \(oom) s")
        let notice = try #require(r.notice)
        #expect(notice < stop && stop < oom - 4, "notice \(notice) s, stop \(stop) s, OOM \(oom) s")
    }

    /// A normal heavy build is never stopped (owner's want): it may get the notice line while
    /// the projection says memory runs out, but a stop needs a real stall or the floor.
    @Test func aHeavyBuildThatLevelsOffIsNeverStopped() throws {
        let cases: [(String, Box, (Double) -> Int64)] = [
            ("no swap: 300 MB/min to 80% (a Swift build on mybox without swap)", Box(ram: Self.mybox.ram, swap: 0),
             levelsOff(from: 1_200 * Self.mb, to: Self.mybox.ram * 80 / 100, perMinute: 300 * Self.mb)),
            ("mybox: 300 MB/min to 80%", Self.mybox,
             levelsOff(from: 1_200 * Self.mb, to: Self.mybox.ram * 80 / 100, perMinute: 300 * Self.mb)),
            ("mybox: 300 MB/min to 92% of RAM", Self.mybox,
             levelsOff(from: 1_500 * Self.mb, to: Self.mybox.ram * 92 / 100, perMinute: 300 * Self.mb)),
            ("2 GB cgroup: 200 MB/min to 80%", Box(ram: 0, swap: 0, cgroup: 2 * Self.gb),
             levelsOff(from: 600 * Self.mb, to: 2 * Self.gb * 80 / 100, perMinute: 200 * Self.mb)),
            ("1 GB cgroup: 150 MB/min to 80%", Box(ram: 0, swap: 0, cgroup: Self.gb),
             levelsOff(from: 200 * Self.mb, to: Self.gb * 80 / 100, perMinute: 150 * Self.mb)),
        ]
        for (name, box, used) in cases {
            let r = try run(box, seconds: 900, used: used)
            #expect(r.extreme == nil && r.oom == nil, "\(name): stopped at \(r.extreme ?? -1) s")
        }
    }

    @Test func aProjectionAloneOnlyGivesTheNotice() throws {
        // The 300 MB/min build to 80% without swap: the projection says under 3 minutes at its
        // peak, so the notice comes; no stall, memory left above the floor: no stop.
        let r = try run(Box(ram: Self.mybox.ram, swap: 0), seconds: 900,
                        used: levelsOff(from: 1_200 * Self.mb, to: Self.mybox.ram * 80 / 100, perMinute: 300 * Self.mb))
        #expect(r.notice != nil && r.extreme == nil)
    }

    @Test func underTheFloorStillGoingIsAStopAtOnce() {
        // No stall reported at all (PSI idle), memory left under the reserve and falling.
        var sig = GuardSignature(GuardThresholds(ram: Self.gb))
        var stoppedAt: Double?
        for t in stride(from: 0.0, through: 120, by: 2) {
            let left = max(0, 400 * Self.mb - Int64(t * 3) * Self.mb)
            sig.add(GuardReading(at: t, pressure: 1, freePercent: 40, swapUsed: 0, compressed: 0, diskFree: 50 * Self.gb,
                                 memoryLeft: left, swapTotal: 0))
            if case .extreme = sig.verdict, stoppedAt == nil { stoppedAt = t }
        }
        let at = try? #require(stoppedAt)
        #expect(at.map { $0 <= 114 } == true, "stopped at \(stoppedAt ?? -1)")  // the floor (64 MB) at 112 s
    }

    @Test func theCgroupsOwnPressureCounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kore-guard-psi-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func put(_ path: String, _ text: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try put("proc/meminfo", "MemTotal: 16777216 kB\nMemAvailable: 14000000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n")
        try put("proc/pressure/memory", "some avg10=0.00 avg60=0 avg300=0 total=1\nfull avg10=0.00 avg60=0 avg300=0 total=1\n")
        try put("proc/self/cgroup", "0::/kore-host.service\n")
        try put("sys/fs/cgroup/kore-host.service/memory.max", "1073741824\n")
        try put("sys/fs/cgroup/kore-host.service/memory.current", "536870912\n")
        try put("sys/fs/cgroup/kore-host.service/memory.pressure", "some avg10=42.00 avg60=0 avg300=0 total=1\nfull avg10=20.00 avg60=0 avg300=0 total=1\n")
        let r = GuardLinux(root: root.path).reading(at: 0)
        #expect(r.pressure == 4 && r.memoryLeft == 512 * Self.mb && r.freePercent == 50)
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
