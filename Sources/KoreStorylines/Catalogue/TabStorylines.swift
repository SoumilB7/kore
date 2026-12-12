import AppKit
import KoreUI
import src

final class TabSwitching: Storyline {
    override class var tags: Set<Tag> { [.chat, .gate] }

    static func answer(_ chat: Int, turn: Int) -> String {
        (1...30).map { "Chat \(chat), answer \(turn), paragraph \($0): the scripted CLI says enough here to fill a line or two of the transcript, and then a little more, so that each paragraph wraps." }
            .joined(separator: "\n\n")
    }

    static func script(_ chat: Int) -> CLIScript {
        CLIScript(turns: (1...3).map { turn in [.startTurn, .stream(.answer, answer(chat, turn: turn), chunk: 400), .finishTurn(.completed)] })
    }

    static func chat(_ n: Int, draft: String) -> [any Step] {
        [
            UseScript(script(n)), StartChat("claude"),
            Send("chat \(n), first"), TurnFinished(1), Send("chat \(n), second"), TurnFinished(2),
            WaitForFocus(.id(StoryID.Composer.field)), TypeText(draft),
            Expect("“\(draft)” in the draft") { try $0.activeChat().draft == draft },
            Scroll(.answer(turn: 2), to: .by(n == 2 ? -900 : -300 - 70 * CGFloat(n))),
        ]
    }

    override func steps() -> [any Step] {
        [OpenFolder()] + Self.chat(1, draft: "draft one") + Self.chat(2, draft: "draft two") + Self.chat(3, draft: "draft three") + [
            SwitchTab(1), SwitchTab(2), SwitchTab(3), SwitchTab(1), SwitchTab(3), SwitchTab(2), SwitchTab(1),

            TypeText(" more"),
            Expect("the typing in chat 1's draft") { try $0.activeChat().draft == "draft one more" },
            SwitchTab(2),
            Expect("nothing of chat 1's typing to undo in chat 2") { story in
                story.window?.firstResponder?.undoManager?.canUndo == false
            },
            SwitchTab(1),

            StartChat("claude"), WaitForFocus(.id(StoryID.Composer.field)),
            Expect("the new chat's empty draft in the composer") { story in SwitchTab.composerText(story) == "" },
            TypeText("draft four"),
            SwitchTab(3), SwitchTab(2), SwitchTab(1), SwitchTab(3), SwitchTab(4), SwitchTab(3),

            SwitchTab(1), Pace(20), Send("chat 1, third"),
            Expect("chat 1's reply streaming") { try $0.activeChat().isRunning },
            Press(.tab(2)),
            Expect("chat 1's reply to finish while hidden") { story in
                story.app.workspace?.tabs.first?.chat.map { !$0.isRunning && $0.rows.last?.text == Self.answer(1, turn: 3) } ?? false
            },
            Press(.tab(1)),
            Expect("its whole reply drawn, at the end") { story in
                guard let chat = story.app.chat, let last = chat.storyTranscript.entries.last, last.kind == .answer,
                    let element = StoryElement(StoryID.Transcript.answer(last.id)), let view = element.registeredView
                else { return false }
                return last.text == Self.answer(1, turn: 3) && !view.visibleRect.isEmpty
            },

            Expect("one CLI per chat, none started again") { _ in ScriptedWorld.shared.backends.count == 4 },
        ]
    }
}

final class TabComesBackDrawn: Storyline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var variants: [Variant] { [.claude, .codex] }

    static let turns = 8

    static func answer(_ chat: Int, turn: Int) -> String {
        guard turn % 2 == 0 else { return "Chat \(chat), answer \(turn): short." }
        let paragraphs = (1...(10 * turn)).map { i in
            i % 7 == 0
                ? "```swift\nlet chat = \(chat), turn = \(turn), line = \(i)\nprint(chat + turn + line)\n```"
                : i % 5 == 0 ? "- one point\n- another point, \(i)\n- a last one" : String(repeating: "Chat \(chat), turn \(turn), paragraph \(i), wrapping. ", count: 1 + i % 4)
        }
        return paragraphs.joined(separator: "\n\n")
    }

    static func chat(_ n: Int) -> [any Step] {
        let script = CLIScript(turns: (1...turns).map { turn in [.startTurn, .stream(.answer, answer(n, turn: turn), chunk: 2000), .finishTurn(.completed)] })
        return [UseScript(script), StartChat()] + (1...turns).flatMap { turn -> [any Step] in [Send("chat \(n), turn \(turn)"), TurnFinished(turn)] }
    }

    override func steps() -> [any Step] {
        [OpenFolder()] + Self.chat(1) + [
            Scroll(.answer(turn: Self.turns), to: .by(-6000)), WaitIdle(),
        ] + Self.chat(2) + Self.chat(3) + Self.chat(4) + [
            Press(.tab(2)), WaitIdle(), Press(.tab(3)), WaitIdle(), Press(.tab(4)), WaitIdle(),
            Linger(seconds: 3),
            Press(.tab(1)), WaitIdle(),
            ExpectRowsDrawn(),
            Linger(seconds: 3),
            ExpectRowsDrawn(),
        ]
    }
}

private struct Linger: Step {
    let seconds: Double
    var label: String { "Wait \(Int(seconds)) s" }
    func run(_ story: StoryContext) async throws { try await Task.sleep(for: .seconds(seconds)) }
}

private struct ExpectRowsDrawn: Step {
    var label: String { "Expect the transcript's rows drawn" }

    func run(_ story: StoryContext) async throws {
        let chat = try story.activeChat()
        var seen = "no scroll view"
        do {
            try await story.until("rows drawn", timeout: .seconds(4)) {
                guard let scroll = chat.storyTranscript.scrollView, scroll.window != nil, let document = scroll.documentView else { return false }
                let visible = document.convert(scroll.contentView.bounds, from: scroll.contentView)
                let shown = SwitchTab.rowIDs(chat).filter { SwitchTab.top(of: $0) != nil }.count
                let faded = scroll.isHiddenOrHasHiddenAncestor
                    || sequence(first: scroll.layer, next: { $0?.superlayer }).contains { $0.map { $0.isHidden || $0.opacity < 0.01 } ?? false }
                seen = "document \(Int(document.frame.height)), visible \(Int(visible.minY))–\(Int(visible.maxY)), \(shown) rows in view\(faded ? ", faded" : "")"
                return document.bounds.intersects(visible) && shown > 0 && !faded
            }
        } catch StoryFailure.timedOut {
            throw StoryFailure.expectation("rows drawn (found \(seen))")
        }
    }
}

struct Pace: Step {
    let rate: Double
    var label: String { "Stream at \(Int(rate)) deltas a second" }
    init(_ rate: Double) { self.rate = rate }
    func run(_ story: StoryContext) async throws {
        ScriptedWorld.shared.rate = rate
        for backend in ScriptedWorld.shared.backends { backend.rate = rate }
    }
}

struct SwitchTab: Step {
    let n: Int
    var label: String { "Switch to tab \(n), and find it as it was" }
    init(_ n: Int) { self.n = n }

    func run(_ story: StoryContext) async throws {
        let memory = story.stash(TabMemory.self) { TabMemory() }
        if let chat = story.app.chat { memory.left[chat.id] = TabMemory.Left(chat) }
        try await Press(.tab(n)).run(story)
        let chat = try await story.wait("tab \(n) to be the active one") {
            story.app.workspace.flatMap { $0.tabs.indices.contains(n - 1) && $0.activeTab === $0.tabs[n - 1] ? $0.activeTab.chat : nil }
        }
        try await WaitForFocus(.id(StoryID.Composer.field)).run(story)
        guard let left = memory.left[chat.id] else { return }
        do {
            try await story.until("tab \(n) as it was left") {
                chat.rows == left.rows && chat.draft == left.draft && Self.composerText(story) == left.draft
                    && left.place.map { place in Self.top(of: place.id).map { abs($0 - place.top) < 0.5 } ?? false } ?? true
            }
        } catch StoryFailure.timedOut {
            let top = left.place.flatMap { Self.top(of: $0.id) }
            throw StoryFailure.expectation(
                "tab \(n) as it was left: \(chat.rows.count) rows (was \(left.rows.count)), draft “\(chat.draft)” (was “\(left.draft)”), "
                    + "composer “\(Self.composerText(story) ?? "?")”, row top \(top.map { "\($0)" } ?? "gone") (was \(left.place.map { "\($0.top)" } ?? "none"))")
        }
    }

    @MainActor static func composerText(_ story: StoryContext) -> String? {
        var view = StoryElement(StoryID.Composer.field)?.view
        while let current = view {
            if let text = current as? NSTextView { return text.string }
            if let field = current as? NSTextField { return field.stringValue }
            view = current.superview
        }
        return nil
    }

    @MainActor static func top(of id: StoryID) -> CGFloat? {
        guard let element = StoryElement(id), let frame = element.frame, let view = element.registeredView,
            !view.visibleRect.isEmpty
        else { return nil }
        return frame.maxY
    }

    @MainActor static func rowIDs(_ chat: Chat) -> [StoryID] {
        chat.storyTranscript.entries.compactMap { entry in
            switch entry.kind {
            case .user: StoryID.Transcript.user(entry.id)
            case .answer: StoryID.Transcript.answer(entry.id)
            default: nil
            }
        }
    }
}

@MainActor
final class TabMemory {
    struct Left {
        let rows: [StoryRow]
        let draft: String
        let place: (id: StoryID, top: CGFloat)?

        @MainActor init(_ chat: Chat) {
            rows = chat.rows
            draft = chat.draft
            place = SwitchTab.rowIDs(chat).lazy.compactMap { id in SwitchTab.top(of: id).map { (id, $0) } }.first
        }
    }

    var left: [UUID: Left] = [:]
}



final class TabOverflow: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { CLIScript(turns: [[.startTurn, .wait(.interrupt), .finishTurn(.interrupted)]]) }
    static let notes = "notes.md"

    override func steps() -> [any Step] {
        super.steps() + [
            Send("keep going"),
            Expect("the first chat's turn running") { try $0.activeChat().isRunning },
            WriteFiles([(Self.notes, "# Notes\n")]),
        ]
            + FileTabState.open(Self.notes) + [
                OpenTabs(28),
                Expect("thirty tabs") { $0.app.workspace?.tabs.count == 30 },
                StripCheck.shown("the new tab", at: 30),
                ExpectElement(.id(StoryID.Titlebar.tabName)),
                StripCheck.counted,

                Press(.id(StoryID.Titlebar.overflow)),
                ExpectElement(.id(StoryID.Titlebar.hiddenTabs), .visible),
                ExpectElement(.hiddenTab(1).action(.working)),
                Snapshot("hidden-tabs"),
                Do("Resize with the hidden-tab list open") { story in
                    story.window?.setContentSize(CGSize(width: 760, height: 600))
                },
                ExpectElement(.id(StoryID.Titlebar.hiddenTabs), .absent),
                Do("Restore the window size") { story in
                    story.window?.setContentSize(story.windowSize)
                },
                Press(.id(StoryID.Titlebar.overflow)),
                Press(.hiddenTab(1)),
                Expect("the first tab active") { $0.app.workspace.map { $0.activeTab === $0.tabs[0] } ?? false },
                ExpectElement(.id(StoryID.Titlebar.hiddenTabs), .absent),
                StripCheck.shown("the first tab", at: 1),
                StripCheck.counted,

                Key(.cmd("9")),
                StripCheck.shown("the last tab", at: 30),

                Press(.id(StoryID.Titlebar.overflow)),
                Press(.hiddenTab(2)),
                Expect("the file's tab active") { $0.app.workspace?.storyActiveFile == Self.notes },
                StripCheck.shown("the file's tab", at: 2),

                Key(.cmd("1")),
                Press(.id(StoryID.Titlebar.overflow)),
                ExpectElement(.id(StoryID.Titlebar.hiddenTabs), .visible),
                Key(.escape),
                ExpectElement(.id(StoryID.Titlebar.hiddenTabs), .absent),

                Press(.id(StoryID.Titlebar.newtab)),
                StripCheck.shown("the new tab", at: 31),
            ]
            + Array(repeating: CloseLast() as any Step, count: 27) + [
                Expect("four tabs") { $0.app.workspace?.tabs.count == 4 },
                ExpectElement(.id(StoryID.Titlebar.overflow), .absent),
                ExpectElement(.id(StoryID.Titlebar.tabName), .absent),
                StripCheck.shown("the first tab", at: 1),
                StripCheck.shown("the last tab", at: 4),
            ]
    }
}

final class TabFit: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    static let titles = [
        "CM-main-review", "CM-MP sync", "CM-data checks", "Ncdex sync", "Evidence portal", "Orders plan",
        "MP_ACCESS fix", "Bugs-list", "Helm chart", "Asana import", "Bugs triage",
    ]
    static let least = 4
    static let widths: [CGFloat] = Array(stride(from: 1800, through: 640, by: -20))
    static let shots: Set<CGFloat> = [1340, 1440, 1560]

    override func steps() -> [any Step] {
        super.steps() + [
            OpenTabs(Self.titles.count - 1),
            Do("Name the tabs") { story in
                guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the workspace") }
                for (tab, title) in zip(workspace.tabs, Self.titles) { tab.chat?.adoptName(title) }
            },
            Expect("eleven named tabs") { story in story.app.workspace?.tabs.map(\.title) == Self.titles },
            FitAcross(widths: Self.widths, least: Self.least, shots: Self.shots),
            Do("Restore the window size") { story in story.window?.setContentSize(story.windowSize) },
        ]
    }
}

private struct FitAcross: Step {
    let widths: [CGFloat]
    let least: Int
    let shots: Set<CGFloat>
    var label: String { "Narrow the window from \(Int(widths.first ?? 0)) to \(Int(widths.last ?? 0)), reading every tab's title" }
    var timeout: Duration? { .seconds(120) }

    func run(_ story: StoryContext) async throws {
        guard let window = story.window else { throw StoryFailure.modelMissing("the window") }
        var lines: [String] = []
        var problems: [String] = []
        for width in widths {
            window.setContentSize(CGSize(width: width, height: story.windowSize.height))
            let fit = try await TabFitReading.settled(story, width: width)
            lines.append("\(Int(width)): " + fit.line)
            problems += fit.problems(least).map { "\(Int(width)): \($0)" }
            if shots.contains(width) { try await Snapshot("width-\(Int(width))").run(story) }
        }
        try lines.joined(separator: "\n").write(to: story.outputs.appendingPathComponent("tab-fit.txt"), atomically: true, encoding: .utf8)
        guard problems.isEmpty else {
            throw StoryFailure.expectation(
                "every tab in view showing \(least)+ characters of its name, nothing kept back (\(problems.count) problems): "
                    + problems.prefix(6).joined(separator: "; "))
        }
    }
}

@MainActor
struct TabFitReading: Equatable {
    struct Tab: Equatable {
        let title: String
        let active: Bool
        let frame: CGRect
        let room: CGRect?
    }

    var count = 0
    var strip = CGRect.zero
    var tabs: [Tab] = []
    var name: CGRect?
    var counted: Int?
    var controls = ""

    static func read(_ story: StoryContext) -> TabFitReading {
        var reading = TabFitReading()
        guard let workspace = story.app.workspace, let strip = StoryElement(StoryID.Tabs.strip)?.frame else { return reading }
        reading.count = workspace.tabs.count
        reading.strip = strip
        for (i, tab) in workspace.tabs.enumerated() {
            guard let id = workspace.storyTabID(at: i), let frames = StripCheck.frames(story, i + 1), StripCheck.inside(frames.tab, frames.strip)
            else { continue }
            reading.tabs.append(Tab(title: tab.title, active: tab === workspace.activeTab, frame: frames.tab, room: StoryElement(id.part(.title))?.frame))
        }
        reading.name = StoryElement(StoryID.Titlebar.tabName)?.frame
        reading.counted = StoryElement(StoryID.Titlebar.overflow) == nil ? nil : StripCheck.shownCount()
        let named: [(String, StoryID)] = [("+", StoryID.Titlebar.newtab), ("agents", StoryID.Titlebar.agents), ("history", StoryID.Titlebar.history)]
        reading.controls = named.compactMap { label, id in StoryElement(id)?.frame.map { "\(label) \(Int($0.minX))+\(Int($0.width))" } }.joined(separator: ", ")
        return reading
    }

    static func settled(_ story: StoryContext, width: CGFloat) async throws -> TabFitReading {
        final class Last {
            var reading: TabFitReading?
            var since = ContinuousClock.now
        }
        let last = Last()
        return try await story.wait("the title row to settle at \(Int(width))") {
            let now = read(story)
            if now != last.reading {
                last.reading = now
                last.since = .now
                return nil
            }
            return ContinuousClock.now - last.since >= .milliseconds(100) && !now.tabs.isEmpty ? now : nil
        }
    }

    var named: Bool { name == nil }

    func problems(_ least: Int) -> [String] {
        var problems: [String] = []
        for tab in tabs {
            if tab.active, let name {
                let shown = Self.visible(tab.title, in: name.width - 6, ellipsis: true)
                if shown < min(least, tab.title.count) { problems.append("the active name before the strip shows \(shown) characters in \(Int(name.width))") }
                continue
            }
            guard let room = tab.room else {
                problems.append("“\(tab.title)” shows no name (tab \(Int(tab.frame.width)))")
                continue
            }
            let shown = Self.visible(tab.title, in: room.width, ellipsis: named)
            if shown < min(least, tab.title.count) {
                problems.append("“\(tab.title)” shows \(shown) characters in \(fmt(room.width)) of a \(fmt(tab.frame.width)) tab")
            }
            let kept = tab.frame.maxX - room.maxX
            if !tab.active, shown < tab.title.count, kept > 8.5 {
                problems.append("“\(tab.title)” keeps \(fmt(kept)) back after its cut name")
            }
        }
        let out = count - tabs.count
        if out > 0, counted != out { problems.append("\(out) tabs out of view, »\(counted.map(String.init) ?? "none")") }
        return problems
    }

    var line: String {
        let inactive = tabs.first { !$0.active }
        let fewest = tabs.filter { !$0.active }.compactMap { tab in tab.room.map { (Self.visible(tab.title, in: $0.width, ellipsis: named), tab.title) } }.min { $0.0 < $1.0 }
        return "strip \(fmt(strip.width)), \(named ? "names" : "letters, name \(fmt(name?.width ?? 0))"), tab \(fmt(inactive?.frame.width ?? 0)), "
            + "room \(fmt(inactive?.room?.width ?? 0)), \(tabs.count)/\(count) in view\(counted.map { ", »\($0)" } ?? ""), "
            + "fewest \(fewest.map { "\($0.0) (\($0.1))" } ?? "-"); \(controls)"
    }

    private func fmt(_ v: CGFloat) -> String { String(format: "%.1f", v) }

    static func visible(_ title: String, in width: CGFloat, ellipsis: Bool) -> Int {
        let font = NSFont.systemFont(ofSize: 13)
        func measure(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: [.font: font]).width }
        if measure(title) <= width + 0.5 { return title.count }
        let dots = ellipsis ? measure("…") : 0
        var shown = 0
        for k in 1..<max(title.count, 1) where measure(String(title.prefix(k))) + dots <= width + 0.5 { shown = k }
        return shown
    }
}

private struct CloseLast: Step {
    var label: String { "Close the last tab" }

    func run(_ story: StoryContext) async throws {
        guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the workspace") }
        let count = workspace.tabs.count
        workspace.storySelect(tabAt: count - 1)
        try await Key(.cmd("w")).run(story)
        try await story.until("\(count - 1) tabs") { workspace.tabs.count == count - 1 }
    }
}

@MainActor
enum StripCheck {
    static func shown(_ what: String, at n: Int) -> Expect {
        Expect("\(what) wholly in the strip", found: { story in frames(story, n).map { "\($0.tab) in \($0.strip)" } ?? "no frame" }) { story in
            frames(story, n).map { inside($0.tab, $0.strip) } ?? false
        }
    }

    static let counted = Expect(
        "»N to count the tabs out of view", found: { story in "»\(shownCount() ?? -1), \(outOfView(story)) out of view" }
    ) { story in shownCount() == outOfView(story) }

    static func frames(_ story: StoryContext, _ n: Int) -> (tab: CGRect, strip: CGRect)? {
        guard let id = story.app.workspace?.storyTabID(at: n - 1), let tab = StoryElement(id)?.frame,
            let strip = StoryElement(StoryID.Tabs.strip)?.frame
        else { return nil }
        return (StoryElement(id.part(.close))?.frame.map(tab.union) ?? tab, strip)
    }

    static func inside(_ tab: CGRect, _ strip: CGRect) -> Bool { strip.insetBy(dx: -0.5, dy: -0.5).contains(tab) }

    static func shownCount() -> Int? {
        let prefix = "titlebar.overflow.count["
        return StoryRegistry.ids.lazy.compactMap { id in id.hasPrefix(prefix) ? Int(id.dropFirst(prefix.count).dropLast()) : nil }.first
    }

    static func outOfView(_ story: StoryContext) -> Int {
        guard let count = story.app.workspace?.tabs.count else { return -1 }
        return count - (0..<count).count { frames(story, $0 + 1).map { inside($0.tab, $0.strip) } ?? false }
    }
}

final class WindowReopenOneChat: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    private var session: String?

    override func steps() -> [any Step] {
        [
            Do("Kore started from a chat's shell") { _ in
                Workspace.storyLaunch = ["KORE_AGENT_PASS": "story-pass", "KORE_AGENT_SOCKET": "/tmp/kore-story.sock"]
            }
        ] + super.steps() + [
            Send("Say OK"), TurnFinished(1),
            Do("Note the chat's session") { [self] story in session = try story.activeChat().listedId },
            Do("its CLI lists the chat") { [self] story in
                guard let session else { throw StoryFailure.modelMissing("the chat's session") }
                ScriptedWorld.shared.list(session, provider: story.variant?.provider ?? "claude", folder: story.folder, title: "Say OK")
            },
            Expect("one tab, the chat") { [self] story in story.app.workspace?.tabs.count == 1 && session != nil },
            Do("Close the window") { story in story.window?.close() },
            Expect("the window closed") { story in story.app.workspace?.window?.isVisible != true },
            OpenFolder(),
            Expect("the one tab back with the chat, not a New tab", found: { story in
                story.app.workspace.map { $0.tabs.map(\.title).joined(separator: ", ") }
            }) { [self] story in
                guard let workspace = story.app.workspace, workspace.window?.isVisible == true else { return false }
                let tabs = workspace.tabs
                guard tabs.count == 1, let chat = tabs[0].chat else { return false }
                return chat.listedId == session && chat.providerID == (story.variant?.provider ?? "claude")
            },
        ]
    }
}
