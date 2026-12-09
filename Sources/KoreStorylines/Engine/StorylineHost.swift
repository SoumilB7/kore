import AppKit
import KoreCore
import KoreLink
import KoreUI
import src

@MainActor
package enum StorylineHost {
    private static var runner: Runner?
    private static var launched: NSObjectProtocol?

    package static func install(arguments: [String]) {
        let options = Options(arguments)
        KoreFolders.place(options.folders)
        // Don't use NSApplicationCrashOnExceptions here: with it on, windows scroll differently than in the app.
        KoreApplication.install()
        KoreApplication.reported = { Runner.exceptionReported($0) }
        CrashTrap.install()
        AgentGrants.install()
        if options.list {
            for story in Runner.discover() {
                let tags = story.tags.map(\.name).sorted().joined(separator: ",")
                let variants = story.variants.map(\.name).filter { !$0.isEmpty }
                print("\(story.storyName)  [\(tags)]" + (variants.isEmpty ? "" : "  × \(variants.joined(separator: ", "))"))
            }
            exit(0)
        }
        // AppKit parses argv as -key value pairs and opens leftovers as files; the value must be the string "NO".
        UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])
        StoryHost.installed = true
        StorylineSeams.events = { chat, event in Runner.current?.record(chat, event) }
        GeneralPasteboardGuard.install()
        if !options.flags.realInput { OffscreenWindows.install() }
        let runner = Runner(selection: options.selection, flags: options.flags, out: options.out)
        self.runner = runner
        launched = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Kore Dev: storylines")
                let report = await runner.run()
                ProcessInfo.processInfo.endActivity(activity)
                print(report.text)
                print("report: \(options.out.path)")
                fflush(stdout)
                JupyterEngine.shared.terminate()
                exit(report.passed ? 0 : 1)
            }
        }
    }

    struct Options {
        var selection = Runner.Selection()
        var flags = RunFlags()
        var list = false
        var out = FileManager.default.temporaryDirectory
            .appendingPathComponent("kore-storylines/\(Int(Date().timeIntervalSince1970))", isDirectory: true)

        init(_ arguments: [String]) {
            var args = arguments.dropFirst().makeIterator()
            while let arg = args.next() {
                switch arg {
                case "--tag": selection.tags = Set((args.next() ?? "").split(separator: ",").map { Tag(String($0)) })
                case "--name": selection.names = Set((args.next() ?? "").split(separator: ",").map(String.init))
                case "--provider": selection.provider = args.next()
                case "--drop": flags.drop = true
                case "--help", "-h":
                    print("kore-storylines --tag T | --name A,B | --list [--provider claude|codex] [--size WxH] [--out DIR] [--drop]")
                    exit(2)
                case "--list": list = true
                case "--out": out = URL(fileURLWithPath: args.next() ?? out.path, isDirectory: true)
                case "--cli": flags.cli = args.next() == "process" ? .process : .scripted
                case "--live": flags.cli = .live(model: args.next() ?? "haiku")
                case "--record": flags.record = true
                case "--fake-cli": flags.fakeCLI = args.next().map { URL(fileURLWithPath: $0) }
                case "--cassettes": flags.cassettes = args.next().map { URL(fileURLWithPath: $0, isDirectory: true) }
                case "--real-input": flags.realInput = true
                case "--real-input-dry":
                    flags.realInput = true
                    flags.realInputDry = true
                case "--real-keys": flags.realKeys = true
                case "--size":
                    let wh = (args.next() ?? "").split(separator: "x").compactMap { Double($0) }
                    if wh.count == 2 { flags.size = CGSize(width: wh[0], height: wh[1]) }
                case "--replay":
                    for item in (args.next() ?? "").split(separator: ";") {
                        let parts = item.split(separator: "|").map(String.init)
                        if parts.count == 3 { flags.replays[parts[0]] = (URL(fileURLWithPath: parts[1], isDirectory: true), parts[2]) }
                    }
                default:
                    break
                }
            }
            flags.realKeys = flags.realKeys && flags.realInput
        }

        var folders: KoreFolders.Places { KoreFolders.Places(under: out.appendingPathComponent("kore-data", isDirectory: true)) }
    }
}

// AppKit pulls a titled window back partly onto a screen unless the ordering is intercepted.
@MainActor
enum OffscreenWindows {
    static let origin = NSPoint(x: -30_000 - CGFloat(ProcessInfo.processInfo.processIdentifier % 64) * 3_000, y: -30_000)
    static var allowed: Set<ObjectIdentifier> = []

    private typealias Order = @convention(c) (NSWindow, Selector, NSWindow.OrderingMode, Int) -> Void

    static func install() {
        let order = #selector(NSWindow.order(_:relativeTo:))
        if let method = class_getInstanceMethod(NSWindow.self, order) {
            let original = unsafeBitCast(method_getImplementation(method), to: Order.self)
            let replacement: @convention(block) (NSWindow, NSWindow.OrderingMode, Int) -> Void = { window, place, other in
                if place != .out { MainActor.assumeIsolated { moveAway(window) } }
                original(window, order, place, other)
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        let constrain = #selector(NSWindow.constrainFrameRect(_:to:))
        if let method = class_getInstanceMethod(NSWindow.self, constrain) {
            let replacement: @convention(block) (NSWindow, NSRect, NSScreen?) -> NSRect = { _, rect, _ in rect }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
    }

    private static func moveAway(_ window: NSWindow) {
        guard !allowed.contains(ObjectIdentifier(window)) else { return }
        guard NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else { return }
        window.setFrameOrigin(origin)
    }
}
