import Foundation
import Testing

@testable import KoreCore

@Suite("Resource guard: Linux signature")
struct GuardLinuxSignatureTests {
    struct Box {
        var ram: Int64
        var swap: Int64
        var cgroup: Int64?
    }

    static let gb: Int64 = 1 << 30
    static let mb: Int64 = 1 << 20
    static let mybox = Box(ram: 3_865_470_566, swap: 2_254_857_830)

    func run(_ box: Box, seconds: Double, stalls: Bool = true, used: (Double) -> Int64) throws -> (extreme: Double?, notice: Double?, oom: Double?, leftAtStop: Int64?) {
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
        var extreme: Double?, notice: Double?, oom: Double?, leftAtStop: Int64?
        for t in stride(from: 0.0, through: seconds, by: 2) {
            let u = used(t)
            let inRAM = min(u, limit - limit / 32)
            let swapped = max(0, u - inRAM)
            if oom == nil, u >= limit + box.swap { oom = t }
            let available = max(0, limit - inRAM)
            let edge = box.cgroup == nil ? 0.9 : 0.85
            let some = stalls && (Double(u) > Double(limit) * edge || swapped > 0) ? 30.0 : 0.5
            let full = swapped > 0 ? 15.0 : 0
            let psi = "some avg10=\(some) avg60=0 avg300=0 total=1\nfull avg10=\(full) avg60=0 avg300=0 total=1\n"
            if box.cgroup != nil {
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
            let reading = linux.reading(at: t)
            engine.add(reading)
            switch engine.verdict {
            case .extreme: if extreme == nil { extreme = t; leftAtStop = reading.memoryLeft }; if notice == nil { notice = t }
            case .notice: if notice == nil { notice = t }
            case .calm: break
            }
            if oom != nil { break }
        }
        return (extreme, notice, oom, leftAtStop)
    }

    func runaway(from: Int64, perMinute: Int64) -> (Double) -> Int64 { { t in from + Int64(Double(perMinute) * t / 60) } }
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
        let box = Box(ram: 0, swap: 0, cgroup: Self.gb)
        let r = try run(box, seconds: 300, used: runaway(from: 100 * Self.mb, perMinute: 600 * Self.mb))
        let oom = try #require(r.oom)
        let stop = try #require(r.extreme, "never stopped; OOM at \(oom) s")
        let notice = try #require(r.notice)
        #expect(notice < stop && stop < oom - 4, "notice \(notice) s, stop \(stop) s, OOM \(oom) s")
    }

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
        let r = try run(Box(ram: Self.mybox.ram, swap: 0), seconds: 900,
                        used: levelsOff(from: 1_200 * Self.mb, to: Self.mybox.ram * 80 / 100, perMinute: 300 * Self.mb))
        #expect(r.notice != nil && r.extreme == nil)
    }

    @Test func underTheFloorStillGoingIsAStopAtOnce() {
        var sig = GuardSignature(GuardThresholds(ram: Self.gb))
        var stoppedAt: Double?
        for t in stride(from: 0.0, through: 120, by: 2) {
            let left = max(0, 400 * Self.mb - Int64(t * 3) * Self.mb)
            sig.add(GuardReading(at: t, pressure: 1, freePercent: 40, swapUsed: 0, compressed: 0, diskFree: 50 * Self.gb,
                                 memoryLeft: left, swapTotal: 0))
            if case .extreme = sig.verdict, stoppedAt == nil { stoppedAt = t }
        }
        #expect((stoppedAt ?? .infinity) <= 114, "stopped at \(stoppedAt ?? -1)")
    }

    @Test(arguments: [(600, 150), (1_200, 300)])
    func theStopFloorScalesWithSpeed(_ perMinuteMB: Int64, _ leftAtLeastMB: Int64) throws {
        let box = Box(ram: 0, swap: 0, cgroup: Self.gb)
        let r = try runNoStall(box, seconds: 300, used: runaway(from: 100 * Self.mb, perMinute: perMinuteMB * Self.mb))
        let left = try #require(r.leftAtStop, "never stopped; OOM at \(r.oom ?? -1) s")
        #expect(left >= leftAtLeastMB * Self.mb, "\(perMinuteMB) MB/min: stopped with \(left >> 20) MB left")
        #expect(r.extreme.map { $0 < (r.oom ?? .infinity) } == true)
    }

    @Test func aPlateauAt80PercentOfATight1GBCgroupIsNeverStopped() throws {
        let r = try runNoStall(Box(ram: 0, swap: 0, cgroup: Self.gb), seconds: 300,
                               used: levelsOff(from: 15 * Self.mb, to: Self.gb * 80 / 100, perMinute: 300 * Self.mb))
        #expect(r.extreme == nil && r.oom == nil)
    }

    func runNoStall(_ box: Box, seconds: Double, used: (Double) -> Int64) throws -> (extreme: Double?, notice: Double?, oom: Double?, leftAtStop: Int64?) {
        try run(box, seconds: seconds, stalls: false, used: used)
    }

    @Test func aBoxChatGetsTheNoticeOnceWhileThePSIIsIdle() {
        let system = MadeUpGuardSystem(rootPID: 990_901)
        var engine = GuardEngine(GuardThresholds(ram: Self.gb))
        let roots = [system.root.identity: GuardOwner.chat("box-chat")]
        var notices = 0, stops = 0
        for t in stride(from: 0.0, through: 240, by: 2) {
            _ = system.reading(at: t)
            let left = 900 * Self.mb - Int64(t * 100 / 60) * Self.mb
            let reading = GuardReading(at: t, pressure: 1, freePercent: 60, swapUsed: 0, compressed: 0, diskFree: 50 * Self.gb,
                                       memoryLeft: left, swapTotal: 0)
            for action in engine.tick(reading, processes: system.processes(), roots: roots, kore: 1) {
                if case .notice = action { notices += 1 }
                if case .stop = action { stops += 1 }
            }
        }
        #expect(notices == 1 && stops == 0, "notices \(notices), stops \(stops)")
    }

    @Test func aLeakOnTheBoxIsStoppedWhileAFlatBuildWritesMore() {
        var engine = GuardEngine(GuardThresholds(ram: 8 * Self.gb))
        let build = GuardProcess(pid: 20, ppid: 10, start: 2, name: "claude", footprint: 300 * Self.mb, written: 0)
        let leak = GuardProcess(pid: 30, ppid: 10, start: 3, name: "codex", footprint: 200 * Self.mb, written: 0)
        let roots = [build.identity: GuardOwner.chat("build"), leak.identity: GuardOwner.chat("leak")]
        var stops: [GuardUnit] = []
        for t in stride(from: 0.0, through: 120, by: 2) {
            let reading = GuardReading(at: t, pressure: 4, freePercent: 10, swapUsed: 0, compressed: 0, diskFree: 50 * Self.gb,
                                       memoryLeft: 2 * Self.gb - Int64(t / 60 * Double(Self.gb)), swapTotal: 0)
            let table = [
                GuardProcess(pid: 10, ppid: 1, start: 1, name: "kore-host", footprint: 100 * Self.mb, written: 0), build, leak,
                GuardProcess(pid: 21, ppid: 20, start: 4, name: "bash", footprint: 4 * Self.mb, written: 0),
                GuardProcess(pid: 22, ppid: 21, start: 5, name: "swift-build", footprint: 2 * Self.gb, written: Int64(t / 60 * 2 * Double(Self.gb))),
                GuardProcess(pid: 31, ppid: 30, start: 6, name: "bash", footprint: 4 * Self.mb, written: 0),
                GuardProcess(pid: 32, ppid: 31, start: 7, name: "python3", footprint: Self.gb + Int64(t / 60 * Double(Self.gb)), written: 0),
            ]
            for case .stop(let unit, _) in engine.tick(reading, processes: table, roots: roots, kore: 10) { stops.append(unit) }
        }
        #expect(!stops.isEmpty && stops.allSatisfy { $0.owner == .chat("leak") && $0.top.pid == 31 })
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
        var sig = GuardSignature(GuardThresholds(ram: Self.mybox.ram))
        for t in stride(from: 0.0, through: 90, by: 2) {
            let swapped = Int64(1_500 + t * 5) * Self.mb
            sig.add(GuardReading(at: t, pressure: 2, freePercent: 3, swapUsed: swapped, compressed: 0, diskFree: 50 * Self.gb,
                                 memoryLeft: Self.mybox.swap - swapped + 120 * Self.mb, swapTotal: Self.mybox.swap))
        }
        guard case .extreme = sig.verdict else { Issue.record("not extreme: \(sig.verdict)"); return }
        #expect(GuardThresholds(ram: 16 * Self.gb).thrashSwap == 16 * Self.gb)
    }
}
