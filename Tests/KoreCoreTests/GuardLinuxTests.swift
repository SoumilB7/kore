import Foundation
import Testing

@testable import KoreCore

/// kore-host's reader of its own box (`GuardLinux`) on a made-up /proc: PSI, meminfo, the memory
/// cgroup, and this user's processes with their memory, writes, start and arguments.
@Suite("Resource guard: Linux reader")
struct GuardLinuxTests {
    /// A box: 8 GB, 1 GB available, 3 GB of 4 swapped, PSI under pressure; a cgroup at 6 of 7 GB;
    /// pid 500 (ours, python3 train.py, 2 GB + 1 GB swapped), 600 (another user's), 700 (a zombie).
    func box(psi: String? = "some avg10=23.50 avg60=10.00 avg300=2.00 total=123\nfull avg10=4.00 avg60=1.00 avg300=0.10 total=45\n",
             cgroupMax: String = "7516192768") throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kore-guard-linux-\(UUID().uuidString)")
        func put(_ path: String, _ text: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try put("proc/meminfo", "MemTotal:        8388608 kB\nMemFree:          100000 kB\nMemAvailable:    1048576 kB\nSwapTotal:       4194304 kB\nSwapFree:        1048576 kB\n")
        if let psi { try put("proc/pressure/memory", psi) }
        try put("proc/stat", "cpu  1 2 3\nbtime 1764770000\n")
        try put("proc/self/cgroup", "0::/user.slice/kore-host.service\n")
        try put("sys/fs/cgroup/user.slice/kore-host.service/memory.max", cgroupMax + "\n")
        try put("sys/fs/cgroup/user.slice/kore-host.service/memory.current", "6442450944\n")
        let uid = getuid()
        // stat: pid (comm) state ppid pgrp session tty tpgid flags minflt cminflt majflt cmajflt utime stime cutime cstime priority nice threads itreal starttime …
        try put("proc/500/stat", "500 (python3 (x)) S 400 500 400 0 -1 0 0 0 0 0 10 5 0 0 20 0 4 0 12345 0 0\n")
        try put("proc/500/status", "Name:\tpython3\nUid:\t\(uid)\t\(uid)\t\(uid)\t\(uid)\nVmRSS:\t 2097152 kB\nVmSwap:\t 1048576 kB\n")
        try put("proc/500/io", "rchar: 1\nwchar: 2\nwrite_bytes: 5368709120\n")
        try Data("python3\0train.py\0--big\0".utf8).write(to: root.appendingPathComponent("proc/500/cmdline"))
        try put("proc/600/stat", "600 (sshd) S 1 600 600 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 100 0 0\n")
        try put("proc/600/status", "Name:\tsshd\nUid:\t0\t0\t0\t0\nVmRSS:\t 1024 kB\n")
        try put("proc/700/stat", "700 (gone) Z 500 700 400 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 200 0 0\n")
        try put("proc/700/status", "Name:\tgone\nUid:\t\(uid)\t\(uid)\t\(uid)\t\(uid)\n")
        return root
    }

    @Test func aBoxUnderPressureReadsAsTheMacsLevelsWithItsCgroupsRoom() throws {
        let root = try box()
        defer { try? FileManager.default.removeItem(at: root) }
        let linux = GuardLinux(root: root.path)
        let r = linux.reading(at: 7)
        #expect(r.pressure == 2)            // some avg10 23.5
        #expect(r.freePercent == 12)        // the cgroup: 1 GB of 7 left (meminfo says 12.5%)
        #expect(r.swapUsed == 3 << 30)
        #expect(r.compressed == 0)
        #expect(r.pressured)
        #expect(linux.ram == 7_516_192_768)  // the cgroup's limit, under RAM
    }

    @Test func pressureLevelsAndOldKernels() throws {
        #expect(GuardLinux.pressure("some avg10=1.00 avg60=0 avg300=0 total=1\nfull avg10=0.00 avg60=0 avg300=0 total=0") == 1)
        #expect(GuardLinux.pressure("some avg10=40.00 avg60=0 avg300=0 total=1\nfull avg10=12.50 avg60=0 avg300=0 total=0") == 4)
        #expect(GuardLinux.pressure("") == nil)
        let root = try box(psi: nil, cgroupMax: "max")
        defer { try? FileManager.default.removeItem(at: root) }
        let linux = GuardLinux(root: root.path)
        let r = linux.reading(at: 0)
        #expect(r.pressure == 1 && r.freePercent == 12)  // no PSI, no limit: meminfo alone
        #expect(linux.ram == 8 << 30)
    }

    @Test func onlyThisUsersLiveProcessesWithMemoryWritesAndStart() throws {
        let root = try box()
        defer { try? FileManager.default.removeItem(at: root) }
        let linux = GuardLinux(root: root.path)
        let table = linux.processes()
        #expect(table.map(\.pid) == [500])  // not root's sshd, not the zombie
        let p = try #require(table.first)
        #expect(p.name == "python3 (x)" && p.ppid == 400)
        #expect(p.footprint == 3 << 30 && p.written == 5 << 30)
        #expect(abs(p.start - (1_764_770_000 + 12345 / GuardLinux.ticksPerSecond)) < 0.001)
        #expect(linux.start(500) == p.start && linux.start(700) == nil && linux.start(999) == nil)
        #expect(linux.arguments(500) == ["python3", "train.py", "--big"])
        #expect(GuardLines.command(p, arguments: linux.arguments(500) ?? []) == "python3 train.py")
    }

    @Test func theLinesNameTheMachine() {
        let p = GuardProcess(pid: 9, ppid: 1, start: 1, name: "python3", footprint: 3 << 30, written: 0)
        let unit = GuardUnit(owner: .chat("c"), top: p.identity, members: [p.identity], isRoot: false, footprint: 3 << 30, growth: 1 << 30, grower: p, named: p)
        let m = GuardMargins(pressuredFor: 40, growthPerMinute: 1 << 30, recentPerMinute: 1 << 30, secondsLeft: 100, swapUsed: 0, diskFree: 10 << 30)
        let line = GuardLines.stopped("python3 train.py", unit: unit, margins: m, on: GuardLines.box)
        #expect(line.hasSuffix("the box was minutes from running out of memory."))
        #expect(GuardLines.isStop("⚠ " + line) && !GuardLines.isStop(line))
        #expect(GuardLines.notice("x", margins: m, on: GuardLines.box).hasPrefix("The box is running low on memory"))
        #expect(GuardLines.stopped("x", unit: unit, margins: m).hasSuffix("the Mac was minutes from running out of memory."))
        #expect(GuardLines.tabTip(on: "the box") == "Stopped to keep the box running")
    }
}
