import AppKit
import KoreUI
import QuartzCore

/// Coming back to Kore, in-process: ten windows (ten chats in the first), then Kore's own
/// handlers for the app becoming active run as macOS runs them, their notifications posted here
/// (Kore isn't activated: the owner keeps the front). Nothing is asserted; the main thread's time
/// in them goes to `activation.notes` in the run's folder, as `NavCost`'s numbers do.
final class ActivationCost: Storyline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        [OpenFolder()] + NavCost.chat(1) + [OpenTabs(9), OpenFolders(9), WaitIdle(), MeasureActivation()]
    }
}

/// Opens `count` more folders, a window each.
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

/// The app becoming active, 20 times (`KORE_ACTIVATION_ROUNDS`: more, for `sample` to watch): the
/// main thread's time in Kore's handlers (the notifications' observers run on it as they're
/// posted), and until it's idle again.
struct MeasureActivation: Step {
    var label: String { "Measure coming back to Kore" }
    var timeout: Duration? { .seconds(600) }

    func run(_ story: StoryContext) async throws {
        func f(_ v: Double) -> String { String(format: "%.1f", v) }
        func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
        var handlers: [Double] = []
        var settled: [Double] = []
        let rounds = ProcessInfo.processInfo.environment["KORE_ACTIVATION_ROUNDS"].flatMap(Int.init) ?? 20
        // Its start, for a `sample` of the process waiting on it.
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

/// Coming back to Kore after its chats worked unseen: a chat streams long answers while every
/// window counts as covered (another app in front), then the windows show again as
/// they do when Kore comes back. The main thread's longest step and the time until it's idle go
/// to `activation.notes`.
final class ComeBackAfterWork: Storyline {
    override class var tags: Set<Tag> { [.chat] }

    static func script() -> CLIScript {
        CLIScript(turns: (1...4).map { turn in
            [.startTurn, .stream(.answer, (0..<4).map { NavCost.answer(turn, turn: $0) }.joined(separator: "\n\n"), chunk: 2000), .finishTurn(.completed)]
        })
    }

    override func steps() -> [any Step] {
        [OpenFolder(), UseScript(Self.script()), StartChat("claude"), WaitIdle(), Do("Every window covered") { _ in ComeBack.cover(true) }]
            + (1...4).flatMap { turn -> [any Step] in [Send("work \(turn)"), TurnFinished(turn)] }
            + [WaitIdle(), MeasureComeBack()]
    }
}

@MainActor enum ComeBack {
    /// Every window covered (`true`) or shown, as AppKit says it when another app comes in front
    /// or Kore comes back.
    static func cover(_ covered: Bool) {
        WindowSight.offscreenShows = !covered
        for window in NSApp.windows { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window) }
    }
}

/// The windows shown again, and Kore's activation posted: the main thread's longest step in the
/// 1.5 s after (what a `stall` line would say).
struct MeasureComeBack: Step {
    var label: String { "Measure coming back after the work" }
    var timeout: Duration? { .seconds(120) }

    func run(_ story: StoryContext) async throws {
        final class Steps: @unchecked Sendable {
            var longest = 0.0
            var last = CACurrentMediaTime()
        }
        let timed = Steps()
        let steps: CFRunLoopActivity = [.afterWaiting, .beforeTimers, .beforeSources, .beforeWaiting]
        // The longest step's frames too, as a `stall-stack` line would give them.
        let stacks = StallStacks(after: 0.1, period: 1, quickPeriod: 0.02)
        stacks.start()
        stacks.quicken(for: 3)
        defer { stacks.stop() }
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, steps.rawValue, true, CFIndex.max) { _, activity in
            let now = CACurrentMediaTime()
            if activity == .beforeWaiting { stacks.idle() } else { stacks.step(now) }
            if activity != .afterWaiting { timed.longest = max(timed.longest, now - timed.last) }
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
        // What follows the posts (SwiftUI's updates, the catch-ups, the frames) runs in the
        // run loop's next steps: watched for a second and a half.
        try await Task.sleep(for: .milliseconds(1500))
        let total = CACurrentMediaTime() - start
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        func f(_ v: Double) -> String { String(format: "%.1f", v * 1000) }
        let frames = stacks.take().map { "\n  " + $0.joined(separator: "\n  ") } ?? ""
        let line = "\(story.name): first step \(f(first)) ms, longest step \(f(timed.longest)) ms in \(f(total)) ms\(frames)\n"
        try ActivationNotes.add(line, in: story)
    }
}

/// Each storyline's line in the run's `activation.notes`.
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
