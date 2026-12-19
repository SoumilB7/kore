import AppKit
import KoreUI
import QuartzCore

final class ActivationCost: Storyline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        [OpenFolder()] + NavCost.chat(1) + [OpenTabs(9), OpenFolders(9), WaitIdle(), MeasureActivation()]
    }
}

struct OpenFolders: Step {
    let count: Int
    var label: String { "Open \(count) more folders" }
    var timeout: Duration? { .seconds(60) }
    init(_ count: Int) { self.count = count }

    func run(_ story: StoryContext) async throws {
        guard let model = AppModel.shared else { throw StoryFailure.other("the app model isn't up") }
        let before = Workspace.all.allObjects.count
        for n in 1...count {
            let folder = story.outputs.appendingPathComponent("window-\(n)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            model.openFolder(folder)
            try await story.until("window \(n)") { Workspace.all.allObjects.count >= before + n }
        }
        try await story.idle()
    }
}

struct MeasureActivation: Step {
    var label: String { "Measure coming back to Kore" }
    var timeout: Duration? { .seconds(600) }

    func run(_ story: StoryContext) async throws {
        func f(_ v: Double) -> String { String(format: "%.1f", v) }
        func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
        var handlers: [Double] = []
        var settled: [Double] = []
        let rounds = ProcessInfo.processInfo.environment["KORE_ACTIVATION_ROUNDS"].flatMap(Int.init) ?? 20
        try Data().write(to: story.outputs.appendingPathComponent("activation.start"))
        for _ in 0..<rounds {
            let start = CACurrentMediaTime()
            NotificationCenter.default.post(name: NSApplication.willBecomeActiveNotification, object: NSApp)
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            handlers.append((CACurrentMediaTime() - start) * 1000)
            try await story.idle()
            settled.append((CACurrentMediaTime() - start) * 1000)
        }
        let windows = Workspace.all.allObjects.count
        let line = "\(story.name) windows \(windows): handlers median \(f(median(handlers))) ms, max \(f(handlers.max() ?? 0)); "
            + "to idle median \(f(median(settled))) ms, max \(f(settled.max() ?? 0))\n"
        try ActivationNotes.add(line, in: story)
    }
}

final class ComeBackAfterWork: Storyline {
    override class var tags: Set<Tag> { [.chat] }
    override class var variants: [Variant] { [.claude, .codex] }

    static let rounds = 4, turnsEach = 2

    static func script() -> CLIScript {
        CLIScript(turns: (1...(rounds * turnsEach)).map { turn in
            [.startTurn, .stream(.answer, (0..<4).map { NavCost.answer(turn, turn: $0) }.joined(separator: "\n\n"), chunk: 2000), .finishTurn(.completed)]
        })
    }

    override func steps() -> [any Step] {
        [OpenFolder(), UseScript(Self.script()), StartChat(), WaitIdle()] + (0..<Self.rounds).flatMap { round -> [any Step] in
            [Do("Every window covered") { _ in ComeBack.cover(true) }]
                + (1...Self.turnsEach).flatMap { n -> [any Step] in
                    let turn = round * Self.turnsEach + n
                    return [Send("work \(turn)"), TurnFinished(turn)]
                }
                + [WaitIdle(), WaitDrawn(), MeasureComeBack(round: round + 1)]
        }
    }
}

final class WorkInFront: Storyline {
    override class var tags: Set<Tag> { [.chat] }
    override class var variants: [Variant] { [.claude, .codex] }

    override func steps() -> [any Step] {
        let each = ComeBackAfterWork.turnsEach
        return [OpenFolder(), UseScript(ComeBackAfterWork.script()), StartChat(), WaitIdle()] + (0..<ComeBackAfterWork.rounds).flatMap { round -> [any Step] in
            [Do("Meter the work") { _ in ComeBack.meter = CoveredMeter() }]
                + (1...each).flatMap { n -> [any Step] in [Send("work \(round * each + n)"), TurnFinished(round * each + n)] }
                + [WaitIdle(), WaitDrawn(), Do("Note what the work cost") { story in
                    guard let cost = ComeBack.meter?.read() else { return }
                    let line = String(format: "%@ %@ round %d: in front: main busy %.0f ms (longest step %.0f ms, %d over a frame), process CPU %.0f ms\n",
                        story.name, story.variant?.provider ?? "claude", round + 1, cost.main, cost.longest, cost.over, cost.cpu)
                    try ActivationNotes.add(line, in: story)
                }]
        }
    }
}

struct WaitDrawn: Step {
    var label: String { "Wait until the covered chat has drawn its rows" }

    func run(_ story: StoryContext) async throws {
        try await story.until("the covered chat drawn") { story.app.chat?.storyTranscript.drawPending == false }
        try await story.idle()
    }
}

@MainActor enum ComeBack {
    static func cover(_ covered: Bool) {
        if covered { meter = CoveredMeter() }
        ScrollLog.write("story", covered ? "covered" : "shown")
        WindowSight.offscreenShows = !covered
        for window in NSApp.windows { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window) }
    }

    static var meter: CoveredMeter?
}

@MainActor final class CoveredMeter {
    private final class Busy: @unchecked Sendable {
        var total = 0.0
        var woke = 0.0
        var longest = 0.0
        var over = 0
    }
    private let busy = Busy()
    private let cpuAtStart = CoveredMeter.cpu()
    private var observer: CFRunLoopObserver?

    init() {
        let busy = busy
        let steps: CFRunLoopActivity = [.afterWaiting, .beforeWaiting]
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, steps.rawValue, true, CFIndex.max) { _, activity in
            let now = CACurrentMediaTime()
            if activity == .afterWaiting {
                busy.woke = now
            } else if busy.woke > 0 {
                let step = now - busy.woke
                busy.total += step
                busy.longest = max(busy.longest, step)
                if step > 1.0 / 60 { busy.over += 1 }
                busy.woke = 0
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    func read() -> (main: Double, longest: Double, over: Int, cpu: Double) {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        return (busy.total * 1000, busy.longest * 1000, busy.over, (Self.cpu() - cpuAtStart) * 1000)
    }

    private static func cpu() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(usage.ru_utime) + s(usage.ru_stime)
    }
}

struct MeasureComeBack: Step {
    let round: Int
    var label: String { "Measure coming back after the work (\(round))" }
    var timeout: Duration? { .seconds(120) }

    func run(_ story: StoryContext) async throws {
        final class Steps: @unchecked Sendable {
            var longest = 0.0
            var last = CACurrentMediaTime()
            var over: [Int] = []
        }
        let timed = Steps()
        let covered = ComeBack.meter?.read()
        let steps: CFRunLoopActivity = [.afterWaiting, .beforeTimers, .beforeSources, .beforeWaiting]
        let stacks = StallStacks(after: 0.05, period: 1, quickPeriod: 0.01, perMinute: 10)
        stacks.start()
        stacks.quicken(for: 3)
        defer { stacks.stop() }
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, steps.rawValue, true, CFIndex.max) { _, activity in
            let now = CACurrentMediaTime()
            if activity == .beforeWaiting { stacks.idle() } else { stacks.step(now) }
            if activity != .afterWaiting {
                let step = now - timed.last
                timed.longest = max(timed.longest, step)
                if step > 1.0 / 60 { timed.over.append(Int(step * 1000)) }
            }
            timed.last = now
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        let start = CACurrentMediaTime()
        timed.last = start
        NotificationCenter.default.post(name: NSApplication.willBecomeActiveNotification, object: NSApp)
        ComeBack.cover(false)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        let first = CACurrentMediaTime() - start
        timed.longest = max(timed.longest, first)
        try await Task.sleep(for: .milliseconds(1500))
        let total = CACurrentMediaTime() - start
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        ScrollLog.write("story", "measured")
        ScrollLog.flushNow()
        func f(_ v: Double) -> String { String(format: "%.1f", v * 1000) }
        let frames = stacks.take().map { "\n  " + $0.joined(separator: "\n  ") } ?? ""
        let over = timed.over.isEmpty ? "" : "; steps over a frame: \(timed.over.map(String.init).joined(separator: " "))"
        let away = covered.map { String(format: "; while covered: main busy %.0f ms (longest step %.0f ms, %d over a frame), process CPU %.0f ms", $0.main, $0.longest, $0.over, $0.cpu) } ?? ""
        let line = "\(story.name) \(story.variant?.provider ?? "claude") round \(round): first step \(f(first)) ms, longest step \(f(timed.longest)) ms in \(f(total)) ms\(over)\(away)\(frames)\n"
        try ActivationNotes.add(line, in: story)
    }
}

enum ActivationNotes {
    static func add(_ line: String, in story: StoryContext) throws {
        let url = story.outputs.appendingPathComponent("activation.notes")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
