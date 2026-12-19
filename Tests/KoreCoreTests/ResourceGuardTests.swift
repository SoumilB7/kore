import Foundation
import Testing

@testable import KoreCore

@Suite("Resource guard")
struct ResourceGuardTests {
    static let GB: Int64 = 1 << 30
    static let ram: Int64 = 16 << 30
    var t: GuardThresholds { GuardThresholds(ram: Self.ram) }

    static func curve(_ points: [(Double, Double)]) -> (Double) -> Int64 {
        { m in
            guard let i = points.firstIndex(where: { $0.0 >= m }) else { return Int64(points.last!.1 * Double(GB)) }
            if i == 0 { return Int64(points[0].1 * Double(GB)) }
            let (m0, v0) = points[i - 1], (m1, v1) = points[i]
            return Int64((v0 + (v1 - v0) * (m - m0) / (m1 - m0)) * Double(GB))
        }
    }

    static func run(_ minutes: Double, _ reading: (Double) -> GuardReading) -> [(Double, GuardVerdict)] {
        var s = GuardSignature(GuardThresholds(ram: ram))
        var out: [(Double, GuardVerdict)] = []
        var at = 0.0
        while at <= minutes * 60 {
            s.add(reading(at))
            out.append((at / 60, s.verdict))
            at += 2
        }
        return out
    }

    static func isExtreme(_ v: GuardVerdict) -> Bool { if case .extreme = v { true } else { false } }
    static func isNotice(_ v: GuardVerdict) -> Bool { if case .notice = v { true } else { false } }

    @Test func todaysCurveIsExtremeMinutesBeforeTheFreeze() {
        let disk = Self.curve([(0, 11.7), (1, 11.71), (2, 11.47), (3, 9.63), (5, 6.55), (6, 4.18), (9, 3.41), (10, 3.28), (11, 2.96), (14, 3.16), (15, 3.0)])
        let verdicts = Self.run(15) { at in
            let free = disk(at / 60)
            return GuardReading(at: at, pressure: at >= 120 ? 2 : 1, freePercent: at >= 120 ? 12 : 40,
                                swapUsed: Int64(11.7 * Double(Self.GB)) - free, compressed: 5 * Self.GB, diskFree: free)
        }
        let firstExtreme = verdicts.first { Self.isExtreme($0.1) }?.0
        let firstNotice = verdicts.first { Self.isNotice($0.1) }?.0
        #expect(firstExtreme != nil && firstExtreme! >= 4 && firstExtreme! <= 6)
        #expect(15 - (firstExtreme ?? 15) >= 8)
        #expect(firstNotice != nil && firstNotice! < firstExtreme!)
    }

    @Test func heavyBuildsAreNeverStopped() {
        let bursts = Self.run(20) { at in
            let cycle = at.truncatingRemainder(dividingBy: 120)
            let swap = Int64(min(cycle, 30) / 30 * 0.5 * Double(Self.GB)) + Int64(at / 600) * Self.GB
            let short = at.truncatingRemainder(dividingBy: 240) < 180
            return GuardReading(at: at, pressure: short ? 2 : 1, freePercent: short ? 15 : 30, swapUsed: swap, compressed: 6 * Self.GB, diskFree: 30 * Self.GB)
        }
        #expect(bursts.allSatisfy { $0.1 == .calm })
        let steady = Self.run(6) { at in
            GuardReading(at: at, pressure: 4, freePercent: 8, swapUsed: Int64(at / 60 * 1.2 * Double(Self.GB)), compressed: 6 * Self.GB,
                         diskFree: 30 * Self.GB - Int64(at / 60 * 1.2 * Double(Self.GB)))
        }
        #expect(steady.allSatisfy { $0.1 == .calm })
    }

    static func tight(_ at: Double) -> GuardReading {
        GuardReading(at: at, pressure: 2, freePercent: 12, swapUsed: 2 * GB, compressed: 6 * GB, diskFree: 5 * GB - Int64(at / 60 * 1.2 * Double(GB)))
    }

    static func writing(_ mb: Int64) -> [GuardProcess] {
        table(growth: 0).map { $0.pid == 302 ? p(302, 301, "swift-frontend", 900, written: mb) : $0 }
    }

    @Test func aBuildWritingOnATightDiskIsSaidButNeverStopped() {
        let verdicts = Self.run(4, Self.tight)
        #expect(!verdicts.contains { Self.isExtreme($0.1) })
        #expect(verdicts.contains { if case .notice(let m) = $0.1 { m.cause == .disk } else { false } })
        var e = GuardEngine(t)
        var actions: [GuardAction] = []
        for at in stride(from: 0.0, through: 240, by: 2) {
            actions += e.tick(Self.tight(at), processes: Self.writing(Int64(at / 60 * 1228)), roots: Self.roots, kore: 100, link: Self.link)
        }
        #expect(!actions.contains { if case .stop = $0 { true } else { false } })
        let notices = actions.compactMap { if case .notice(let u, let m) = $0 { (u, m) } else { nil } }
        #expect(notices.count == 1 && notices.first?.0.top.pid == 300 && notices.first?.1.cause == .disk)
        #expect(notices.first.map { GuardLines.notice("swift build", margins: $0.1) }
            == "The Mac is running low on disk: `swift build` here is writing 1.2 GB/min.")
    }

    @Test func aLeakIsStoppedEvenWhileABuildWritesMore() {
        var e = GuardEngine(t)
        var stops: [GuardUnit] = []
        for at in stride(from: 0.0, through: 240, by: 2) {
            let grown = at / 60 * 1.5
            let r = GuardReading(at: at, pressure: 2, freePercent: 10, swapUsed: Int64(grown * Double(Self.GB)), compressed: 6 * Self.GB,
                                 diskFree: Int64((9 - grown * 2) * Double(Self.GB)))
            let leak = Int64(at / 60 * 1536)
            let table = Self.table(growth: 0).map { p -> GuardProcess in
                switch p.pid {
                case 302: Self.p(302, 301, "swift-frontend", 900, written: leak * 2)
                case 502: Self.p(502, 501, "Python", 600 + leak)
                default: p
                }
            }
            for case .stop(let unit, _) in e.tick(r, processes: table, roots: Self.roots, kore: 100, link: Self.link) { stops.append(unit) }
        }
        #expect(!stops.isEmpty && stops.allSatisfy { $0.owner == .chat("B") && $0.top.pid == 260 })
    }

    @Test func everyConditionNeedsItsWindow() {
        let room = 4 * Self.GB
        let noPressure = Self.run(4) { at in
            GuardReading(at: at, pressure: 1, freePercent: 50, swapUsed: 0, compressed: 0, diskFree: room + Int64(Double(Self.GB) * (4 - at / 60) * 1.5))
        }
        #expect(noPressure.allSatisfy { $0.1 == .calm })
        let noGrowth = Self.run(4) { at in GuardReading(at: at, pressure: 4, freePercent: 5, swapUsed: 3 * Self.GB, compressed: 6 * Self.GB, diskFree: room) }
        #expect(noGrowth.allSatisfy { $0.1 == .calm })
        let spike = Self.run(3) { at in
            GuardReading(at: at, pressure: 4, freePercent: 5, swapUsed: at == 100 ? 12 * Self.GB : Self.GB, compressed: 6 * Self.GB,
                         diskFree: at == 100 ? 2 * Self.GB : 20 * Self.GB)
        }
        #expect(spike.allSatisfy { $0.1 == .calm })
        var s = GuardSignature(t)
        for at in stride(from: 0.0, through: 70, by: 2) {
            s.add(GuardReading(at: at, pressure: at >= 60 ? 4 : 1, freePercent: at >= 60 ? 5 : 50, swapUsed: Int64(at / 60 * 3 * Double(Self.GB)), compressed: 0,
                               diskFree: 4 * Self.GB - Int64(at / 60 * 2 * Double(Self.GB))))
        }
        #expect(s.verdict == .calm)
    }

    @Test func swapPastRAMStillGrowingIsExtremeWithDiskToSpare() {
        let v = Self.run(3) { at in
            GuardReading(at: at, pressure: 4, freePercent: 4, swapUsed: 15 * Self.GB + Int64(at / 60 * 1.5 * Double(Self.GB)), compressed: 7 * Self.GB,
                         diskFree: 200 * Self.GB)
        }
        let first = v.first { Self.isExtreme($0.1) }?.0
        #expect(first != nil && first! > 0.6 && first! < 1.4)
    }

    static func p(_ pid: Int32, _ ppid: Int32, _ name: String, _ mb: Int64, written: Int64 = 0, start: Double = 1000) -> GuardProcess {
        GuardProcess(pid: pid, ppid: ppid, start: start + Double(pid), name: name, footprint: mb << 20, written: written << 20)
    }

    static func table(growth: Int64, orphaned: Bool = true) -> [GuardProcess] {
        [p(100, 1, "Kore", 400), p(200, 100, "claude", 300), p(300, 200, "zsh", 2), p(301, 300, "swift-build", 300),
         p(302, 301, "swift-frontend", 900 + growth / 4), p(303, 301, "swift-frontend", 900 + growth / 4),
         p(400, orphaned ? 1 : 300, "node", 300 + growth / 8),
         p(250, 100, "claude", 300), p(260, 250, "zsh", 2), p(270, 260, "kore-devrun", 3),
         p(500, 1, "kore-devrun", 5), p(501, 500, "zsh", 3), p(502, 501, "Python", 600 + growth, written: growth),
         p(600, 1, "Brave Browser", 900 + growth * 3), p(700, 100, "codex", 200, start: 5000), p(701, 700, "zsh", 3, start: 5000)]
    }

    static let roots: [GuardProcess.Identity: GuardOwner] = [
        .init(pid: 200, start: 1200): .chat("A"),
        .init(pid: 250, start: 1250): .chat("B"),
        .init(pid: 700, start: 1700): .chat("C"),
    ]
    static func link(_ p: GuardProcess) -> Int32? { p.pid == 500 ? 270 : nil }

    static func remembered() -> [GuardProcess.Identity: GuardAttribution.Owned] {
        var memory: [GuardProcess.Identity: GuardAttribution.Owned] = [:]
        _ = GuardAttribution.owners(table(growth: 0, orphaned: false), roots: roots, kore: 100, memory: &memory, link: link)
        return memory
    }

    @Test func everyProcessGoesToTheChatThatStartedItEvenOrphaned() throws {
        let then = Dictionary(Self.table(growth: 0).map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var memory = Self.remembered()
        let units = GuardAttribution.units(now: Self.table(growth: 2048), then: then, roots: Self.roots, kore: 100, memory: &memory, link: Self.link)
        let byTop = Dictionary(units.map { ($0.top.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let build = try #require(byTop[300])
        #expect(build.owner == .chat("A") && Set(build.members.map(\.pid)) == [300, 301, 302, 303, 400] && !build.isRoot)
        #expect(build.named.name == "swift-build")
        #expect(byTop[200]?.isRoot == true)
        let download = try #require(byTop[260])
        #expect(download.owner == .chat("B") && Set(download.members.map(\.pid)) == [260, 270, 500, 501, 502] && download.named.name == "Python")
        #expect(download.growth == 2048 << 20 && download.grew == 2048 << 20 && download.wrote == 2048 << 20)
        var m3 = Self.remembered()
        let written = GuardAttribution.units(now: Self.table(growth: 2048), then: then, roots: Self.roots, kore: 100, memory: &m3, link: Self.link, by: .disk)
        #expect(written.first?.top.pid == 260 && written.first?.growth == 2048 << 20)
        #expect(byTop[600] == nil && byTop[700] == nil && byTop[701] == nil && byTop[100] == nil)
        var none: [GuardProcess.Identity: GuardAttribution.Owned] = [:]
        let fresh = GuardAttribution.owners(Self.table(growth: 0), roots: Self.roots, kore: 100, memory: &none, link: Self.link)
        #expect(fresh[400] == nil && fresh[502]?.owner == .chat("B"))
        let culprit = GuardAttribution.culprit(units, systemGrowth: 9 * Self.GB, thresholds: t)
        #expect(culprit?.top.pid == 260)
        var m2 = Self.remembered()
        let small = GuardAttribution.units(now: Self.table(growth: 64), then: then, roots: Self.roots, kore: 100, memory: &m2, link: Self.link)
        #expect(GuardAttribution.culprit(small, systemGrowth: 9 * Self.GB, thresholds: t) == nil)
    }

    static func tick(_ e: inout GuardEngine, at: Double, room: Double, growth: Int64, table: (Int64) -> [GuardProcess] = { table(growth: $0) }) -> [GuardAction] {
        let r = GuardReading(at: at, pressure: 2, freePercent: 10, swapUsed: Int64((9 - room) * Double(GB)), compressed: 6 * GB,
                             diskFree: Int64(room * Double(GB)))
        return e.tick(r, processes: table(growth), roots: roots, kore: 100, link: link)
    }

    @Test func itSaysSoOnceThenStopsOnceThenWaitsItsCooldown() {
        var e = GuardEngine(t)
        var log: [(Double, GuardAction)] = []
        for at in stride(from: 0.0, through: 300, by: 2) {
            let room = 9 - at / 60 * 1.5
            for a in Self.tick(&e, at: at, room: room, growth: Int64(at / 60 * 1500)) { log.append((at, a)) }
        }
        let notices = log.filter { if case .notice = $0.1 { true } else { false } }
        let stops = log.filter { if case .stop = $0.1 { true } else { false } }
        #expect(notices.count == 1)
        #expect(stops.count >= 1)
        if case .stop(let unit, let m)? = stops.first?.1 {
            #expect(unit.owner == .chat("B") && unit.top.pid == 260)
            #expect((m.secondsLeft ?? 999) < 180)
        }
        for (a, b) in zip(stops, stops.dropFirst()) { #expect(b.0 - a.0 >= t.cooldown) }
        #expect(notices[0].0 < stops[0].0)
    }

    @Test func dockersVMIsNamedAndWhatIsntOursIsLeftAlone() {
        let docker = { (g: Int64) in [Self.p(100, 1, "Kore", 400), Self.p(800, 1, "com.apple.Virtualization.VirtualMachine", 2000 + g)] }
        var e = GuardEngine(t)
        var actions: [GuardAction] = []
        for at in stride(from: 0.0, through: 240, by: 2) {
            actions += Self.tick(&e, at: at, room: 9 - at / 60 * 1.5, growth: Int64(at / 60 * 1500), table: docker)
        }
        #expect(actions.filter { if case .docker = $0 { true } else { false } }.count == 1)
        #expect(!actions.contains { if case .stop = $0 { true } else { false } })
        let brave = { (g: Int64) in [Self.p(100, 1, "Kore", 400), Self.p(600, 1, "Brave Browser", 900 + g)] }
        var f = GuardEngine(t)
        actions = []
        for at in stride(from: 0.0, through: 240, by: 2) {
            actions += Self.tick(&f, at: at, room: 9 - at / 60 * 1.5, growth: Int64(at / 60 * 1500), table: brave)
        }
        #expect(actions.filter { if case .notOurs = $0 { true } else { false } }.count == 1)
        #expect(!actions.contains { if case .stop = $0 { true } else { false } })
    }

    @Test func quietWhileMemoryIsFine() {
        var e = GuardEngine(t)
        for at in stride(from: 0.0, through: 120, by: 2) {
            let r = GuardReading(at: at, pressure: 1, freePercent: 50, swapUsed: 0, compressed: Self.GB, diskFree: 40 * Self.GB)
            #expect(e.tick(r, processes: Self.table(growth: Int64(at * 100)), roots: Self.roots, kore: 100, link: Self.link).isEmpty)
        }
    }

    @Test func linesNameTheCommandAsTheOwnerWouldSayIt() {
        let swiftBuild = Self.p(1, 1, "swift-build", 1)
        #expect(GuardLines.command(swiftBuild, arguments: ["/usr/bin/swift-build", "--product", "Kore"]) == "swift build")
        #expect(GuardLines.command(Self.p(2, 1, "Python", 1), arguments: ["/usr/bin/python3", "-u", "/w/train.py", "--big"]) == "python3 train.py")
        #expect(GuardLines.command(Self.p(3, 1, "node", 1), arguments: []) == "node")
        let unit = GuardUnit(owner: .chat("A"), top: .init(pid: 1, start: 1), members: [], isRoot: false, footprint: 6_550_000_000,
                             growth: 0, grower: swiftBuild, named: swiftBuild)
        let m = GuardMargins(pressuredFor: 90, growthPerMinute: 1_288_490_189, recentPerMinute: 0, secondsLeft: 100, swapUsed: 0, diskFree: 0)
        #expect(GuardLines.stopped("swift build", unit: unit, margins: m)
            == "Kore stopped `swift build` (6.1 GB, growing 1.2 GB/min): the Mac was minutes from running out of memory.")
        #expect(GuardLines.modelNote("swift build", unit: unit).hasPrefix("Kore stopped `swift build` (it used 6.1 GB)"))
    }

    @Test func rootsAreKnownByTheVariableTheirProcessStartedWith() {
        let roots = GuardRoots()
        roots.started(42, environment: ["KORE_CHAT": "abc", "PATH": "/bin"], start: 1042)
        roots.started(43, environment: ["PATH": "/bin"], start: 1043)
        roots.register(44, start: 1044, owner: .terminal("t"))
        let ids = roots.identities([Self.p(42, 1, "claude", 1), Self.p(43, 1, "x", 1), Self.p(44, 1, "zsh", 1, start: 2000)])
        #expect(ids == [.init(pid: 42, start: 1042): .chat("abc")])
        roots.ended(42)
        #expect(roots.identities([Self.p(42, 1, "claude", 1)]).isEmpty)
        #expect(GuardOwner(environment: ["KORE_TERMINAL": "t"]) == .terminal("t") && GuardOwner(environment: [:]) == nil)
    }

    #if canImport(Darwin)
    @Test func itEndsATreeByIdentityAndKillsWhatIgnoresTerm() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "trap '' TERM; /bin/sleep 30 & /bin/sh -c \"trap '' TERM; /bin/sleep 31\" & wait"]
        p.environment = ["KORE_CHAT": "guard-test", "PATH": "/bin:/usr/bin"]
        try p.run()
        defer { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        var tree: [GuardProcess.Identity] = []
        for _ in 0..<50 {
            let table = GuardDarwin.processes()
            guard let top = table.first(where: { $0.pid == p.processIdentifier }) else { break }
            tree = GuardDarwin.subtree(top.identity, in: table)
            if tree.count >= 4 { break }
            usleep(20_000)
        }
        #expect(tree.count >= 4)
        #expect(GuardDarwin.arguments(p.processIdentifier)?.first == "/bin/sh")
        GuardDarwin.end([.init(pid: p.processIdentifier, start: 1)], grace: 0.1)
        #expect(GuardDarwin.start(p.processIdentifier) != nil)
        let started = Date()
        let (terminated, killed) = GuardDarwin.end(tree, grace: 0.5)
        #expect(terminated == tree.count && killed >= 2)
        #expect(Date().timeIntervalSince(started) < 2)
        p.waitUntilExit()
        #expect(tree.allSatisfy { id in GuardDarwin.start(id.pid).map { abs($0 - id.start) > 0.001 } ?? true })
    }

    @Test func aFootprintAboveInt64MaxNeverTraps() {
        let bad: UInt64 = 0xe300000000000000
        #expect(GuardDarwin.process(pid: 5, ppid: 1, start: 1, name: "x", footprint: bad, written: 0) == nil)
        #expect(GuardDarwin.process(pid: 5, ppid: 1, start: 1, name: "x", footprint: 0, written: bad) == nil)
        let odd = GuardDarwin.process(pid: 5, ppid: .max, start: 1, name: "x", footprint: 3 << 30, written: 7)
        #expect(odd?.ppid == .max && odd?.footprint == 3 << 30 && odd?.written == 7)
        #expect(GuardMargins.bytes(.infinity) == 0 && GuardMargins.bytes(.nan) == 0 && GuardMargins.bytes(1e30) == 9_000_000_000_000_000_000)
        #expect(GuardDarwin.bytes(.max, 4096) == .max && GuardDarwin.bytes(bad, 1) == .max && GuardDarwin.bytes(10, 4096) == 40960)
    }

    @Test func theMacsReadingsAreThere() {
        let r = GuardDarwin.reading(at: 0)
        #expect([1, 2, 4].contains(r.pressure) && (0...100).contains(r.freePercent) && r.diskFree > 0 && r.compressed >= 0)
        #expect(GuardDarwin.ram >= 4 << 30)
        let me = GuardDarwin.processes().first { $0.pid == getpid() }
        #expect(me != nil && me!.footprint > 0)
    }
    #endif
}
