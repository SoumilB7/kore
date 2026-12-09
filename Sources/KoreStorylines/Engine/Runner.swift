import AppKit
import KoreCore
import KoreUI
import ObjectiveC

@MainActor
final class Runner {
    struct Selection {
        var tags: Set<Tag> = []
        var names: Set<String> = []
        var provider: String?
    }

    private(set) static var current: StoryContext?
    private static var exceptions: [String] = []

    static func exceptionReported(_ exception: NSException) {
        let thrown = exception.callStackSymbols.prefix(12).joined(separator: "\n")
        exceptions.append("Objective-C exception \(exception.name.rawValue): \(exception.reason ?? "")\n\(thrown)")
    }

    private let selection: Selection
    private let flags: RunFlags
    private let out: URL
    private let waits = Waits()
    private let modes: CLIModes

    init(selection: Selection, flags: RunFlags, out: URL) {
        self.selection = selection
        self.flags = flags
        self.out = out
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        modes = CLIModes(
            mode: flags.cli, run: out, cassettes: flags.cassettes ?? out.appendingPathComponent("cassettes"),
            fakeCLI: flags.fakeCLI, record: flags.record)
        waits.start()
    }

    static func discover() -> [Storyline.Type] {
        let count = objc_getClassList(nil, 0)
        guard count > 0 else { return [] }
        let buffer = UnsafeMutablePointer<AnyClass>.allocate(capacity: Int(count))
        defer { buffer.deallocate() }
        let got = objc_getClassList(AutoreleasingUnsafeMutablePointer(buffer), count)
        var found: [Storyline.Type] = []
        for i in 0..<Int(got) {
            let cls: AnyClass = buffer[i]
            let root = ObjectIdentifier(Storyline.self)
            var parent: AnyClass? = class_getSuperclass(cls)
            while let p = parent, ObjectIdentifier(p) != root { parent = class_getSuperclass(p) }
            guard parent != nil, let story = cls as? Storyline.Type, !story.isFamily else { continue }
            found.append(story)
        }
        return found.sorted { $0.storyName < $1.storyName }
    }

    func chosen() -> [(Storyline.Type, Variant)] {
        Self.discover()
            .filter { selection.tags.isEmpty || !$0.tags.isDisjoint(with: selection.tags) }
            .filter { story in if case .live = flags.cli { story.tags.contains(.live) } else { true } }
            .filter { selection.names.isEmpty || selection.names.contains($0.storyName) }
            .flatMap { story in story.variants.map { (story, $0) } }
            .filter { selection.provider == nil || $0.1.provider == nil || $0.1.provider == selection.provider }
    }

    func run() async -> RunReport {
        var report = RunReport()
        _ = KoreAsk.shared
        do {
            try modes.installRun()
        } catch {
            report.stories = [.init(name: "Set up the CLI", variant: "", steps: [.init(label: "\(flags.cli)", outcome: .fail, error: "\(error)")])]
            try? report.write(to: out)
            return report
        }
        var dropped: [String] = []
        for (story, variant) in chosen() {
            if flags.drop {
                dropped += await dropRun(story, variant)
            } else {
                report.stories.append(await run(story, variant))
            }
        }
        modes.finishRun()
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try? (StoryHost.touched.sorted().joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("touched.txt"), atomically: true, encoding: .utf8)
        if flags.drop { try? (dropped.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("drop.tsv"), atomically: true, encoding: .utf8) }
        try? report.write(to: out)
        return report
    }

    private func stalled() -> Int? {
        let gap = waits.longestGap
        guard gap > .seconds(2) else { return nil }
        return Int(gap.components.seconds * 1000 + gap.components.attoseconds / 1_000_000_000_000_000)
    }

    private static func isInput(_ step: any Step) -> Bool {
        let type = String(describing: Swift.type(of: step))
        let passive = ["Expect", "Wait", "Do", "BoxStep", "Use", "Open", "Start", "Write", "RunGit", "Turn", "Snapshot", "Dump", "Show", "Settle", "DevicesSetUp", "Seed", "Offer", "Import", "DriveChatSettle", "DriveBoxOnWelcome", "Look", "Inside", "Release", "SizeWindow", "Resume", "Set", "Send", "Make", "Queue"]
        return type != "Do" && !passive.contains { $0 != "Do" && type.hasPrefix($0) }
    }

    private func dropRun(_ type: Storyline.Type, _ variant: Variant) async -> [String] {
        let story = type.init()
        story.variant = variant
        let inputs = story.steps().enumerated().filter { Self.isInput($0.element) }.map { ($0.offset, $0.element.label) }
        var lines: [String] = []
        for (index, label) in inputs {
            let result = await run(type, variant, dropping: index)
            let failed = result.steps.first { $0.outcome == .fail }
            lines.append([type.storyName, variant.name, "\(index)", label, failed.map { "failed: " + $0.label } ?? "SURVIVED"].joined(separator: "\t"))
        }
        if inputs.isEmpty { lines.append([type.storyName, variant.name, "-", "no input step", "NONE"].joined(separator: "\t")) }
        return lines
    }

    private func run(_ type: Storyline.Type, _ variant: Variant, dropping: Int? = nil) async -> RunReport.StoryResult {
        let name = (variant.name.isEmpty ? type.storyName : "\(type.storyName)-\(variant.name)") + (dropping.map { "-drop\($0)" } ?? "")
        CrashTrap.running(variant.name.isEmpty ? type.storyName : "\(type.storyName) [\(variant.name)]")
        var result = RunReport.StoryResult(name: type.storyName, variant: variant.name)
        let started = ContinuousClock.now
        let story = type.init()
        WindowSight.offscreenShows = !type.seesOcclusion
        story.variant = variant
        if type.tags.contains(.realInput), !flags.realInput {
            result.steps = [.init(label: "Needs --real-input", outcome: .skip)]
            return result
        }
        let real = type.needs.cli == .real
        let outside = real ? RealCLIs() : nil
        defer { outside?.restore() }

        let folder: URL
        switch type.needs.folder {
        case .empty:
            folder = out.appendingPathComponent("folders/\(name)", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        case .replay(let fixture):
            guard let replay = flags.replays[fixture] else {
                result.steps = [.init(label: "Find the replay fixture “\(fixture)”", outcome: .fail, error: "no --replay named \(fixture)")]
                return result
            }
            folder = replay.folder
        }
        if !real {
            do {
                try modes.begin(storyline: type.storyName, provider: variant.provider ?? "claude", folder: folder)
            } catch {
                result.steps = [.init(label: "Set up the \(flags.cli) CLI", outcome: .fail, error: "\(error)")]
                return result
            }
        }
        Self.forgetSaved(folder)
        Workspace.storyLaunch = nil
        StoryUsageCue.reset()
        StoryZoom.reset()
        let defaultsDomain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let defaultsBefore = UserDefaults.standard.persistentDomain(forName: defaultsDomain) ?? [:]
        let shownBefore = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        StoryHost.opened = []
        StoryHost.revealed = []
        StoryHost.picks = []
        StoryHost.pickedFolder = nil
        StoryHost.pickedSave = nil
        FilePaste.storyPlans = []
        StoryHost.firstClicks = type.tags.contains(.drive)
        let context = StoryContext(name: name, flags: flags, folder: folder, outputs: out, waits: waits)
        context.windowSize = flags.size ?? type.needs.window
        context.variant = variant
        Self.current = context

        var failed = false
        var skipping = false
        GeneralPasteboardGuard.install()
        _ = GeneralPasteboardGuard.take()
        let ownerConfig = OwnerConfig.look()
        let seams = SeamHooks.look()
        for (index, step) in story.steps().enumerated() {
            if index == dropping {
                result.steps.append(.init(label: step.label, outcome: .skip))
                continue
            }
            if failed || skipping {
                result.steps.append(.init(label: step.label, outcome: .skip))
                continue
            }
            let stepStart = ContinuousClock.now
            waits.resetGap()
            do {
                let limit = dropping == nil ? nil : Duration.seconds(2)
                let timeout = step.timeout ?? .seconds(5)
                context.timeout = limit.map { min($0, timeout) } ?? timeout
                try await step.run(context)
                if !Self.exceptions.isEmpty {
                    defer { Self.exceptions = [] }
                    throw StoryFailure.expectation(Self.exceptions.joined(separator: "\n"))
                }
                result.steps.append(.init(label: step.label, outcome: .pass, ms: ms(since: stepStart), stalledMs: stalled()))
            } catch let skip as StorySkip {
                skipping = true
                print("\(name): \(skip)")
                result.steps.append(.init(label: step.label, outcome: .skip, ms: ms(since: stepStart), error: "\(skip)"))
            } catch {
                failed = true
                result.steps.append(.init(label: step.label, outcome: .fail, ms: ms(since: stepStart), error: "\(error)", stalledMs: stalled()))
                if dropping == nil { result.files += evidence(context, step: result.steps.count) }
            }
        }
        let log = out.appendingPathComponent("\(name).events.log")
        if (try? (context.eventLog + "\n").write(to: log, atomically: true, encoding: .utf8)) != nil {
            result.files.append(log.lastPathComponent)
        }
        context.finish()
        let leaked = seams.putBack()
        let leftAsking = KoreAsk.storyCancelLeftOpen()
        Self.current = nil
        if let window = context.window {
            window.close()
            _ = try? await waits.until("the window to close", timeout: .seconds(5)) { !window.isVisible ? true : nil }
        }
        let defaultsAfter = UserDefaults.standard.persistentDomain(forName: defaultsDomain) ?? [:]
        let own = folder.standardizedFileURL.path
        let left = Set(defaultsBefore.keys).union(defaultsAfter.keys).filter { key in
            !key.contains(own) && !key.hasPrefix("NSWindow Frame")
                && (defaultsBefore[key] as? NSObject) != (defaultsAfter[key] as? NSObject)
        }.sorted()
        UserDefaults.standard.set(defaultsBefore["archivedClaudeSessions"], forKey: "archivedClaudeSessions")
        if !left.isEmpty {
            let line = "\(name)\t\(left.joined(separator: ","))\n"
            let file = out.appendingPathComponent("defaults-left.tsv")
            if let handle = try? FileHandle(forWritingTo: file) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() }
            else { try? line.write(to: file, atomically: true, encoding: .utf8) }
        }
        let opened = NSApp.windows.filter { $0.isVisible && !shownBefore.contains(ObjectIdentifier($0)) }
        for extra in opened { extra.close() }
        if !opened.isEmpty { _ = try? await waits.until("its other windows to close", timeout: .seconds(5)) { opened.allSatisfy { !$0.isVisible } ? true : nil } }
        if !real {
            result.files += modes.end().map { "removed \($0.path)" }
        }
        result.ms = ms(since: started)
        if let changed = OwnerConfig.changed(since: ownerConfig) {
            result.steps.append(.init(label: "The owner's Claude and Codex settings left alone", outcome: .fail,
                                      error: "this storyline changed \(changed); a storyline writes only its run's CLAUDE_CONFIG_DIR and CODEX_HOME"))
        }
        if let leftAsking {
            result.steps.append(.init(label: "No question left up", outcome: .fail, error: "this storyline left Kore's “\(leftAsking)” question up"))
        }
        if !leaked.isEmpty {
            result.steps.append(.init(label: "Its storyline seams taken out", outcome: .fail,
                                      error: "this storyline left \(leaked.joined(separator: ", ")) set; take it out with story.atFinish"))
        }
        let wrote = GeneralPasteboardGuard.take()
        if !wrote.isEmpty {
            result.steps.append(.init(label: "The owner's clipboard left alone", outcome: .fail,
                                      error: "this storyline wrote NSPasteboard.general (kept on the host's board instead): \(wrote.prefix(3).joined(separator: "; "))"))
        }
        return result
    }

    private static func forgetSaved(_ folder: URL) {
        let suffix = "." + folder.standardizedFileURL.path
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasSuffix(suffix) {
            defaults.removeObject(forKey: key)
        }
    }

    private func evidence(_ context: StoryContext, step: Int) -> [String] {
        var files: [String] = []
        let base = "\(context.name)-step\(step)"
        if let window = context.window, let png = snapshot(window) {
            let url = out.appendingPathComponent("\(base).png")
            if (try? png.write(to: url)) != nil { files.append(url.lastPathComponent) }
        }
        if let chat = context.app.chat {
            let url = out.appendingPathComponent("\(base).rows.txt")
            if (try? chat.dumpLines().joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)) != nil {
                files.append(url.lastPathComponent)
            }
        }
        return files
    }

    private func ms(since start: ContinuousClock.Instant) -> Int {
        let d = ContinuousClock.now - start
        return Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }
}

@MainActor
private final class RealCLIs {
    private let backend = StorylineSeams.backend
    private let accounts = StorylineSeams.accounts
    private let standIns = CLIExecutable.standIns.value
    private let claudeStore = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]

    init() {
        StorylineSeams.backend = nil
        StorylineSeams.accounts = nil
        CLIExecutable.standIns.value = [:]
        unsetenv("CLAUDE_CONFIG_DIR")
    }

    func restore() {
        StorylineSeams.backend = backend
        StorylineSeams.accounts = accounts
        CLIExecutable.standIns.value = standIns
        if let claudeStore { setenv("CLAUDE_CONFIG_DIR", claudeStore, 1) }
    }
}

@MainActor
struct SeamHooks {
    private let set: [String: Bool]
    private let back: @MainActor () -> Void

    private static func hooks() -> [String: Bool] {
        ["backend": StorylineSeams.backend != nil, "events": StorylineSeams.events != nil,
         "accounts": StorylineSeams.accounts != nil, "loginUsage": StorylineSeams.loginUsage != nil,
         "opened": StorylineSeams.opened != nil, "confirm": StorylineSeams.confirm != nil,
         "chooseFile": StorylineSeams.chooseFile != nil, "sessions": StorylineSeams.sessions != nil,
         "historyFile": StorylineSeams.historyFile != nil, "sshHosts": StorylineSeams.sshHosts != nil]
    }

    static func look() -> SeamHooks {
        let (backend, events, accounts) = (StorylineSeams.backend, StorylineSeams.events, StorylineSeams.accounts)
        let (opened, chooseFile, sessions) = (StorylineSeams.opened, StorylineSeams.chooseFile, StorylineSeams.sessions)
        return SeamHooks(set: hooks()) {
            StorylineSeams.backend = backend
            StorylineSeams.events = events
            StorylineSeams.accounts = accounts
            StorylineSeams.opened = opened
            StorylineSeams.chooseFile = chooseFile
            StorylineSeams.sessions = sessions
            StorylineSeams.loginUsage = nil
            StorylineSeams.confirm = nil
            StorylineSeams.historyFile = nil
            StorylineSeams.sshHosts = nil
        }
    }

    func putBack() -> [String] {
        let now = Self.hooks()
        back()
        return set.keys.sorted().filter { now[$0] != set[$0] }
    }

    private init(set: [String: Bool], back: @escaping @MainActor () -> Void) {
        self.set = set
        self.back = back
    }
}

enum OwnerConfig {
    typealias Look = [String: Date?]
    static let home = FileManager.default.homeDirectory(forUser: NSUserName()) ?? FileManager.default.homeDirectoryForCurrentUser
    static let files = [".claude/settings.json", ".claude/settings.local.json", ".codex/config.toml"]

    static func look() -> Look {
        var seen: Look = [:]
        for name in files {
            let path = home.appendingPathComponent(name).path
            seen[name] = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
        return seen
    }

    static func changed(since before: Look) -> String? {
        let now = look()
        let changed = files.filter { (before[$0] ?? nil) != (now[$0] ?? nil) }.map { "~/" + $0 }
        return changed.isEmpty ? nil : changed.joined(separator: ", ")
    }
}
