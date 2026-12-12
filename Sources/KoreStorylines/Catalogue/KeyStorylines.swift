import AppKit
import KoreUI

private let holdTurn: [Beat] = [.startTurn, .tool(name: "Bash", detail: "sleep 600", wait: .interrupt)]

final class TabKeys: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }
    override class var script: CLIScript { CLIScript(turns: [holdTurn]) }

    private var running: UUID?

    static func active(_ n: Int) -> Expect {
        Expect("tab \(n) the active one", found: { story in
            story.app.workspace.map { w in "tab \((w.tabs.firstIndex { $0 === w.activeTab } ?? -1) + 1) of \(w.tabs.count)" }
        }) { story in
            guard let workspace = story.app.workspace, workspace.tabs.indices.contains(n - 1) else { return false }
            return workspace.activeTab === workspace.tabs[n - 1]
        }
    }

    static func tabs(_ count: Int, _ what: String) -> Expect {
        Expect(what, found: { story in story.app.workspace.map { "\($0.tabs.count) tabs" } }) { story in
            story.app.workspace?.tabs.count == count && story.window?.isVisible == true
        }
    }

    @MainActor static func items(_ key: String, _ modifiers: NSEvent.ModifierFlags) -> [String] {
        func walk(_ menu: NSMenu) -> [String] {
            menu.items.flatMap { item -> [String] in
                let mine = item.keyEquivalent.lowercased() == key
                    && item.keyEquivalentModifierMask.intersection([.command, .shift, .option, .control]) == modifiers
                return (mine ? [item.title] : []) + (item.submenu.map(walk) ?? [])
            }
        }
        return NSApp.mainMenu.map(walk) ?? []
    }

    static let welcome = "New Window"

    override func steps() -> [any Step] {
        let question = { [unowned self] (part: StoryID.Part) in
            Locator("the running chat's tab › \(part.rawValue)") { [unowned self] _ in
                running.map { .success(StoryID.Tabs.tab($0).part(part)) } ?? .failure(LocatorMiss("no running chat yet"))
            }
        }
        return super.steps() + [
            StartChat(),
            Expect("the second chat's tab noted") { [unowned self] story in
                running = story.app.workspace?.activeTab.id
                return running != nil
            },
            Command(.newTab),
            Self.tabs(3, "three tabs"), Self.active(3),

            Key(KeyChord(.tab, .control)), Self.active(1),
            Key(KeyChord(.tab, .control)), Self.active(2),
            Key(KeyChord(.tab, [.control, .shift])), Self.active(1),
            Key(KeyChord(.tab, [.control, .shift])), Self.active(3),
            Key(.cmd("1")), Self.active(1),
            Key(.cmd("9")), Self.active(3),
            Key(.cmd("2")), Self.active(2),
            Key(.cmd("5")), Self.active(2),

            Key(.cmd("3")), Key(.cmd("w")),
            Self.tabs(2, "two tabs, the window still open"), Self.active(2),

            Key(.cmd("2")), Send("Run the long job"),
            WaitForEvent("the command to start") { if case .toolStarted = $0 { true } else { false } },
            Key(.cmd("w")),
            WaitForElement(question(.allow)),
            Settle(), Snapshot("close-question"),
            Self.tabs(2, "both tabs still there"),
            Expect("the turn still running") { try $0.activeChat().isRunning },
            Press(question(.cancel)),
            ExpectElement(question(.allow), .absent),
            Expect("the turn still running") { try $0.activeChat().isRunning },
            Key(.cmd("w")), Key(.cmd("w")),
            WaitForElement(question(.allow)),
            Self.tabs(2, "the tab still asking"),
            Expect("a double click's time gone by", timeout: .seconds(6)) { $0.app.workspace?.storyCloseConfirmable == true },
            Key(.cmd("w")),
            Self.tabs(1, "the tab closed, the window still open"),
            Expect("the running chat's tab the one gone") { [unowned self] story in
                story.app.workspace?.tabs.contains { $0.id == running } == false
            },

            Expect("⌥⌘1 Welcome Window, nothing on ⇧⌘1, ⌘W Close Tab", found: { _ in
                "⌥⌘1 \(Self.items("1", [.command, .option])), ⇧⌘1 \(Self.items("1", [.command, .shift])), ⌘W \(Self.items("w", .command))"
            }) { _ in
                Self.items("1", [.command, .option]) == ["New Window"] && Self.items("1", [.command, .shift]).isEmpty
                    && Self.items("w", .command) == ["Close Tab"]
            },
            Expect("no Welcome window yet") { _ in !NSApp.windows.contains { $0.title == Self.welcome && $0.isVisible } },
            Key(.cmdOption("1")),
            Expect("the Welcome window open") { _ in NSApp.windows.contains { $0.title == Self.welcome && $0.isVisible } },
            Expect("the Welcome window closed again") { _ in
                NSApp.windows.filter { $0.title == Self.welcome && $0.isVisible }.forEach { $0.close() }
                return true
            },
        ]
    }
}

final class EscStops: ChatStoryline {
    static let answer = "A short answer, with a sentence to select."
    override class var tags: Set<Tag> { [.chat] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply(answer), holdTurn]) }

    static func interrupts(_ story: StoryContext) throws -> Int {
        try story.scriptedBackend().log.filter { $0 == .interrupt }.count
    }

    static func running(_ what: String) -> Expect {
        Expect("the turn still running, " + what, found: { story in (try? interrupts(story)).map { "\($0) interrupts" } }) { story in
            try story.activeChat().isRunning && interrupts(story) == 0
        }
    }

    static func started(_ n: Int) -> Expect {
        Expect("command \(n) running") { story in
            let started = story.chatEvents().filter { if case .toolStarted = $0 { true } else { false } }.count
            return try started == n && story.activeChat().isRunning
        }
    }

    static func stopped(_ n: Int) -> Expect {
        Expect("turn \(n) stopped", found: { story in (try? interrupts(story)).map { "\($0) interrupts" } }) { story in
            let stopped = story.chatEvents().filter { if case .turnFinished(_, .interrupted, _) = $0 { true } else { false } }.count
            return try stopped == n - 1 && !story.activeChat().isRunning && interrupts(story) == n - 1
        }
    }

    override func steps() -> [any Step] {
        let field = Locator.id(StoryID.Composer.field)
        let usage = Locator.id(StoryID.Composer.command("usage"))
        return super.steps() + [
            Send("Write a sentence"), TurnFinished(1),
            Send("Run the long job"), Self.started(1),
            WaitForFocus(field),

            TypeText("/"), WaitForElement(usage),
            Key(.escape),
            ExpectElement(usage, .absent), Self.running("the menu closed"),
            Key(KeyChord(.backspace)),
            Expect("the draft empty again") { try $0.activeChat().draft.isEmpty },

            Press(.id(StoryID.Composer.slash)), Press(usage),
            Expect("Usage open") { try $0.activeChat().isUsageOpen },
            Key(.escape),
            Expect("Usage closed") { try !$0.activeChat().isUsageOpen }, Self.running("Usage closed"),

            ClickText(.answer(1, [0], at: Self.answer, "sentence"), count: 2),
            Expect("a word selected") { try $0.activeChat().storyTranscript.hasSelection },
            Click(field), WaitForFocus(field),
            Expect("the word still selected") { try $0.activeChat().storyTranscript.hasSelection },
            Key(.escape),
            Expect("the selection gone") { try !$0.activeChat().storyTranscript.hasSelection },
            Self.running("the selection let go"),

            Key(.escape),
            TurnFinished(2), Self.stopped(2),

            Send("Run it again"), Self.started(2),
            ClickText(.answer(1, [0], at: Self.answer, "short")),
            Expect("the keys in the transcript") { try $0.activeChat().storyTranscript.selectionFocused },
            Key(.cmd(".")),
            TurnFinished(3), Self.stopped(3),
        ]
    }
}

final class PromptRecall: ChatStoryline {
    static let first = "The first prompt"
    static let second = "The second prompt\nover two lines"
    static let third = "The third prompt"
    override class var tags: Set<Tag> { [.chat] }

    @MainActor static func textView(_ story: StoryContext) -> NSTextView? {
        func find(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, String(describing: type(of: text)) == "ComposerTextView" { return text }
            return view.subviews.lazy.compactMap(find).first
        }
        return story.window?.contentView.flatMap(find)
    }

    static func shows(_ text: String, _ what: String, atStart: Bool = false) -> Expect {
        Expect(what, found: { story in
            let view = textView(story)
            return "draft “\((try? story.activeChat().draft) ?? "?")”, caret \(view.map { String($0.selectedRange().location) } ?? "?")"
        }) { story in
            guard try story.activeChat().draft == text, let view = textView(story), view.string == text else { return false }
            return view.selectedRange() == NSRange(location: atStart ? 0 : (text as NSString).length, length: 0)
        }
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Send(Self.first), TurnFinished(1),
            Send(Self.second), TurnFinished(2),
            Send(Self.third), TurnFinished(3),
            WaitForFocus(.id(StoryID.Composer.field)),
            Key(.up), Self.shows(Self.third, "the third prompt back, the caret at its start", atStart: true),
            Key(.up), Self.shows(Self.second, "the two-line prompt back, the caret at its start", atStart: true),
            Key(.up), Self.shows(Self.first, "the first at once, no walking up its lines", atStart: true),
            Key(.up), Self.shows(Self.first, "the first still, the oldest", atStart: true),
            Key(.down), Self.shows(Self.second, "the two-line prompt again, the caret at its end"),
            Key(.down), Self.shows(Self.third, "the third at once, no walking down its lines"),
            Key(.down), Self.shows("", "the box empty past the newest"),
            Key(.down), Self.shows("", "the box still empty"),
            Key(.up), Self.shows(Self.third, "the third back once more", atStart: true),
            TypeText("!"), Expect("typed at its start") { try $0.activeChat().draft == "!" + Self.third },
            Key(.up),
            Expect("the typed draft kept, not stepped") { try $0.activeChat().draft == "!" + Self.third },
        ]
    }
}

private struct Settle: Step {
    var label: String { "Let the fade finish" }
    func run(_ story: StoryContext) async throws { try await Task.sleep(for: .milliseconds(400)) }
}
