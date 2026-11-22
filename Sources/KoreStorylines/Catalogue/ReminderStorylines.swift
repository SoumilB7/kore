import AppKit
import Foundation
import KoreUI
import src

// Chat reminders ("alert back", `ChatReminder`): set from the tab's menu in one Kore popup; still
// to come, the tab's mark shows the time left, the tab is a little red and the chat's top says
// when to come back; come, a red dot on the tab (strip, narrow name, »N's row and »N) and at the
// top of the chat's right side. Cleared by the dot, the menu, a message sent; in each window.

@MainActor
enum RemindStory {
    static let picks = ["15 min", "30 min", "1 h", "2 h", "4 h", "Tomorrow 9:00"]

    static func tab(_ story: StoryContext, _ index: Int = 0, in workspace: Workspace? = nil) throws -> ChatTab {
        guard let workspace = workspace ?? story.app.workspace, workspace.tabs.indices.contains(index) else { throw StoryFailure.modelMissing("tab \(index + 1)") }
        return workspace.tabs[index]
    }

    static func chat(_ story: StoryContext, _ index: Int = 0) throws -> Chat {
        guard let chat = try tab(story, index).chat else { throw StoryFailure.modelMissing("tab \(index + 1)'s chat") }
        return chat
    }

    /// The first tab's part `part`.
    static func mark(_ story: StoryContext, _ part: StoryID.Part, tab index: Int = 0) throws -> StoryID {
        StoryID.Tabs.tab(try tab(story, index).id).part(part)
    }

    static func markLocator(_ part: StoryID.Part, tab index: Int = 0) -> Locator {
        Locator("tab \(index + 1)'s \(part.rawValue)") { app in
            guard let tab = app.workspace?.tabs.dropFirst(index).first else { return .failure(LocatorMiss("no tab \(index + 1)")) }
            return .success(StoryID.Tabs.tab(tab.id).part(part))
        }
    }

    /// The first tab's name's width as the strip gives it.
    static func nameWidth(_ story: StoryContext) throws -> CGFloat? { StoryElement(try mark(story, .title))?.frame?.width }

    /// Its menu's row for a reminder set at `at`.
    static func clearRow(_ at: Date) -> String { "Reminder at \(ChatReminders.when(at)) · Clear" }

    /// The first tab's menu, Remind me…, the popup up.
    static var openPopup: [any Step] {
        [
            RightClick(.tab(1)),
        ] + NarrowTabs.menuHas(["Remind me…"]) + [
            PickOption("Remind me…"),
            WaitForElement(.id(StoryID.Ask.card)),
            Expect("the reminder's popup, its picks \(picks.joined(separator: " · "))", found: { _ in "\(KoreAsk.storyOpen ?? "none") \(KoreAsk.storyPicks)" }) { _ in
                KoreAsk.storyOpen == "remind" && KoreAsk.storyPicks == picks && KoreAsk.storyChoices == ["Cancel", "Set"]
            },
        ]
    }

    /// A reminder on chat `index` set straight on it, due in `seconds` (0: due now).
    static func set(_ seconds: TimeInterval, note: String? = nil, tab index: Int = 0) -> Do {
        Do("A reminder on tab \(index + 1)'s chat in \(Int(seconds)) s") { story in
            try chat(story, index).remind(at: Date().addingTimeInterval(seconds), note: note, by: .user)
        }
    }

    /// Waits for chat `index`'s reminder to come.
    static func due(tab index: Int = 0, within seconds: Int = 10) -> Step {
        Until("tab \(index + 1)'s reminder came", timeout: .seconds(seconds)) { story in try chat(story, index).reminderDue }
    }

    static func cleared(tab index: Int = 0) -> [any Step] {
        [
            Expect("the reminder gone") { story in try chat(story, index).reminder == nil },
            ExpectElement(markLocator(.reminder, tab: index), .absent),
            ExpectElement(markLocator(.remindsIn, tab: index), .absent),
            ExpectElement(.id(StoryID.Transcript.reminder), .absent),
            ExpectElement(.id(StoryID.Transcript.reminderBanner), .absent),
        ]
    }
}

/// Waits, as long as `timeout`, for `check`.
struct Until: Step {
    let what: String
    let timeout: Duration?
    let check: @MainActor (StoryContext) throws -> Bool
    var label: String { "Wait until \(what)" }

    init(_ what: String, timeout: Duration, _ check: @escaping @MainActor (StoryContext) throws -> Bool) {
        self.what = what
        self.timeout = timeout
        self.check = check
    }

    func run(_ story: StoryContext) async throws {
        try await story.until(what, timeout: timeout ?? .seconds(10)) { (try? check(story)) == true }
    }
}

/// From the tab's menu: a quick pick, then a typed time and a note. Still to come, the time left
/// in the logo's place (the name as wide as before), the red tint, the line over the chat and the
/// menu's Clear; come, the dots on the tab and the chat's right side; the right one's click clears.
final class ReminderFromMenu: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready.")]) }

    private final class Width { var name: CGFloat = 0 }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("hello"), TurnFinished(1), WaitIdle(),
            ExpectElement(.id(StoryID.Transcript.reminderBanner), .absent),
            ExpectElement(RemindStory.markLocator(.remindsIn), .absent),
            Do("the tab's name width noted") { story in
                guard let width = try RemindStory.nameWidth(story) else { throw StoryFailure.modelMissing("the tab's name") }
                story.stash(Width.self) { Width() }.name = width
            },
        ] + RemindStory.openPopup + [
            Snapshot("remind-popup"),
            Press(.id(StoryID.Ask.choice("1 h"))),
            ExpectElement(.id(StoryID.Ask.card), .absent),
            Expect("an hour from now, set by the owner", found: { story in "\(String(describing: try? RemindStory.chat(story).reminder))" }) { story in
                guard let reminder = try RemindStory.chat(story).reminder else { return false }
                return abs(reminder.at.timeIntervalSinceNow - 3600) < 30 && reminder.setBy == .user && reminder.note == nil
            },
            ExpectElement(RemindStory.markLocator(.remindsIn)),
            Expect("the time left, 1h, where the logo was") { story in try RemindStory.chat(story).reminderLeft == "1h" },
            Expect("the tab's name as wide as before", found: { story in "\(String(describing: try? RemindStory.nameWidth(story))) vs \(story.stash(Width.self) { Width() }.name)" }) { story in
                guard let width = try RemindStory.nameWidth(story) else { return false }
                return abs(width - story.stash(Width.self) { Width() }.name) < 0.5
            },
            Expect("its hover says when", found: { story in ChatReminders.tip(try? RemindStory.chat(story)) }) { story in
                ChatReminders.tip(try RemindStory.chat(story))?.hasPrefix("Reminds you at ") == true
            },
            ExpectElement(.id(StoryID.Transcript.reminderBanner)),
            ExpectElement(.id(StoryID.Transcript.reminder), .absent),
            Snapshot("remind-pending"),
            RightClick(.tab(1)),
            MenuHasClear(),
            Key(.escape),
            // The line's own Clear.
            Press(.id(StoryID.Transcript.reminderBanner.part(.cancel))),
        ] + RemindStory.cleared() + RemindStory.openPopup + [
            TypeText("3s"),
            Click(.id(StoryID.Ask.note)), TypeText("check the deploy"),
            Press(.id(StoryID.Ask.choice("Set"))),
            ExpectElement(.id(StoryID.Ask.card), .absent),
            Expect("in 3 s, its note") { story in
                guard let reminder = try RemindStory.chat(story).reminder else { return false }
                return reminder.at.timeIntervalSinceNow < 4 && reminder.note == "check the deploy"
            },
            ExpectElement(RemindStory.markLocator(.remindsIn)),
            RemindStory.due(),
            ExpectElement(RemindStory.markLocator(.reminder)),
            ExpectElement(RemindStory.markLocator(.remindsIn), .absent),
            ExpectElement(.id(StoryID.Transcript.reminder)),
            ExpectElement(.id(StoryID.Transcript.reminderBanner), .absent),
            Expect("the dot's hover is its note") { story in ChatReminders.tip(try RemindStory.chat(story)) == "check the deploy" },
            Snapshot("remind-due"),
            // Shown, it stays: opening the tab isn't coming back to it.
            Press(.tab(1)), WaitIdle(),
            Expect("still due") { story in try RemindStory.chat(story).reminderDue },
            Press(.id(StoryID.Transcript.reminder)),
        ] + RemindStory.cleared()
    }
}

/// The open menu has the first chat's "Reminder at <time> · Clear", and no "Remind me…".
struct MenuHasClear: Step {
    var label: String { "The menu has the reminder's Clear" }

    func run(_ story: StoryContext) async throws {
        try await WaitForElement(.id(StoryID.Options.panel)).run(story)
        guard let at = try RemindStory.chat(story).reminder?.at else { throw StoryFailure.modelMissing("the reminder") }
        let row = RemindStory.clearRow(at)
        guard StoryMenus.open.contains(row), !StoryMenus.open.contains("Remind me…") else {
            throw StoryFailure.expectation("“\(row)” in the menu (it has \(StoryMenus.open.filter { !$0.isEmpty }))")
        }
    }
}

/// A come reminder cleared from the tab's menu, and by a message sent in the chat.
final class ReminderClearMenuAndSend: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready."), CLIScript.reply("Welcome back.")]) }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("hello"), TurnFinished(1), WaitIdle(),
            RemindStory.set(1), RemindStory.due(),
            ExpectElement(RemindStory.markLocator(.reminder)),
            RightClick(.tab(1)),
            MenuHasClear(),
            PickOptionStarting("Reminder at "),
        ] + RemindStory.cleared() + [
            RemindStory.set(1), RemindStory.due(),
            ExpectElement(.id(StoryID.Transcript.reminder)),
            Send("back"), TurnFinished(2),
        ] + RemindStory.cleared()
    }
}

/// Picks the open popup's item whose title starts with `start`.
struct PickOptionStarting: Step {
    let start: String
    var label: String { "Pick “\(start)…”" }
    init(_ start: String) { self.start = start }

    func run(_ story: StoryContext) async throws {
        try await WaitForElement(.id(StoryID.Options.panel)).run(story)
        guard let index = StoryMenus.open.firstIndex(where: { $0.hasPrefix(start) }) else {
            throw StoryFailure.expectation("“\(start)…” in the menu (it has \(StoryMenus.open.filter { !$0.isEmpty }))")
        }
        try await Press(.id(StoryID.Options.item(index))).run(story)
    }
}

/// A small window: the active chat's name before the strip and the tabs out of view in »N. Still
/// to come, the name and a hidden tab's row show the time left; come, their dots, and »N is red.
final class ReminderNarrow: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var needs: Needs { Needs(window: NarrowTabs.size) }

    private final class Hidden { var id: UUID? }

    private static func hiddenRow(_ story: StoryContext) throws -> StoryID {
        guard let id = story.stash(Hidden.self, make: { Hidden() }).id else { throw StoryFailure.modelMissing("a hidden tab") }
        return StoryID.Titlebar.hiddenTab(id)
    }

    override func steps() -> [any Step] {
        super.steps() + [
            OpenTabs(7),
            Do("the first tab in front") { story in story.app.workspace?.storySelect(tabAt: 0) },
            WaitIdle(),
            ExpectElement(.id(StoryID.Titlebar.tabName)),
            Press(.id(StoryID.Titlebar.overflow)),
            WaitForElement(.id(StoryID.Titlebar.hiddenTabs)),
            Do("a hidden tab picked") { story in
                guard let workspace = story.app.workspace,
                    let tab = workspace.tabs.first(where: { StoryElement(StoryID.Titlebar.hiddenTab($0.id)) != nil })
                else { throw StoryFailure.modelMissing("a hidden tab's row") }
                story.stash(Hidden.self) { Hidden() }.id = tab.id
                tab.chat?.remind(at: Date().addingTimeInterval(45 * 60))
            },
            RemindStory.set(2 * 3600),
            Expect("the hidden row's time left, 45m", found: { story in "\(String(describing: StoryElement((try? Self.hiddenRow(story))?.part(.remindsIn) ?? StoryID.Titlebar.hiddenTabs)))" }) { story in
                StoryElement(try Self.hiddenRow(story).part(.remindsIn)) != nil
            },
            Snapshot("remind-narrow-row"),
            Key(.escape),
            ExpectElement(.id(StoryID.Titlebar.tabName.part(.remindsIn))),
            Expect("the name's time left, 2h") { story in try RemindStory.chat(story).reminderLeft == "2h" },
            ExpectElement(.id(StoryID.Titlebar.overflow.part(.reminder)), .absent),
            Snapshot("remind-narrow-name"),
            // Both come.
            Do("both due now") { story in
                try RemindStory.chat(story).remind(at: Date())
                guard let id = story.stash(Hidden.self, make: { Hidden() }).id, let tab = story.app.workspace?.tabs.first(where: { $0.id == id }) else {
                    throw StoryFailure.modelMissing("the hidden tab")
                }
                tab.chat?.remind(at: Date())
            },
            ExpectElement(.id(StoryID.Titlebar.tabName.part(.reminder))),
            ExpectElement(.id(StoryID.Titlebar.overflow.part(.reminder))),
            ExpectElement(.id(StoryID.Transcript.reminder)),
            Snapshot("remind-narrow-due"),
            Press(.id(StoryID.Titlebar.overflow)),
            WaitForElement(.id(StoryID.Titlebar.hiddenTabs)),
            Expect("the hidden row's dot") { story in StoryElement(try Self.hiddenRow(story).part(.reminder)) != nil },
            Key(.escape),
            Press(.id(StoryID.Transcript.reminder)),
            ExpectElement(.id(StoryID.Titlebar.tabName.part(.reminder)), .absent),
            Expect("»N still red for the hidden one") { _ in StoryElement(StoryID.Titlebar.overflow.part(.reminder)) != nil },
            Do("the hidden one cleared") { story in
                story.app.workspace?.tabs.first { $0.id == story.stash(Hidden.self) { Hidden() }.id }?.chat?.clearReminder()
            },
            ExpectElement(.id(StoryID.Titlebar.overflow.part(.reminder)), .absent),
        ]
    }
}

/// Two windows, a reminder on each one's chat, on the one wait: each comes with its dots in its
/// own window, and each clears there.
final class ReminderTwoWindows: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }

    private static func first(_ story: StoryContext) throws -> (Workspace, NSWindow, Chat) {
        guard let window = story.window, let workspace = Workspace.all.allObjects.first(where: { $0.window === window }), let chat = workspace.tabs.first?.chat else {
            throw StoryFailure.modelMissing("the first window's chat")
        }
        return (workspace, window, chat)
    }

    private static func second(_ story: StoryContext) throws -> (Workspace, NSWindow, Chat) {
        guard let workspace = OpenSecondChat.workspace(story), let window = workspace.window, let chat = workspace.activeTab.chat else {
            throw StoryFailure.modelMissing("the second window's chat")
        }
        return (workspace, window, chat)
    }

    /// Its tab's dot and the right side's, in its own window.
    private static func dots(_ side: (Workspace, NSWindow, Chat)) -> (tab: Bool, right: Bool) {
        let (workspace, window, _) = side
        let tab = workspace.tabs.first.map { StoryElement(StoryID.Tabs.tab($0.id).part(.reminder), in: window) != nil } ?? false
        return (tab, StoryElement(StoryID.Transcript.reminder, in: window) != nil)
    }

    override func steps() -> [any Step] {
        super.steps() + [
            OpenSecondChat(),
            Do("a reminder on each window's chat, in 3 s and 2 s") { story in
                try Self.first(story).2.remind(at: Date().addingTimeInterval(3))
                try Self.second(story).2.remind(at: Date().addingTimeInterval(2))
            },
            Expect("one wait for both, the earliest's") { story in
                guard let at = try Self.second(story).2.reminder?.at, let until = Reminders.shared.waitsUntil else { return false }
                return Reminders.shared.waiting && abs(until.timeIntervalSince(at)) < 0.01
            },
            Until("the second window's came first", timeout: .seconds(10)) { story in try Self.second(story).2.reminderDue },
            Expect("the first window's not yet") { story in try !Self.first(story).2.reminderDue },
            Expect("the second window's dots, in its window", found: { story in (try? Self.second(story)).map { "\(Self.dots($0))" } }) { story in
                Self.dots(try Self.second(story)) == (true, true)
            },
            Until("the first window's came", timeout: .seconds(10)) { story in try Self.first(story).2.reminderDue },
            Expect("the first window's dots, in its window", found: { story in (try? Self.first(story)).map { "\(Self.dots($0))" } }) { story in
                Self.dots(try Self.first(story)) == (true, true)
            },
            Expect("no wait left") { _ in !Reminders.shared.waiting },
            Snapshot("remind-two-windows"),
            Do("the first window's right dot clicked") { story in
                let (_, window, _) = try Self.first(story)
                guard let press = StoryElement(StoryID.Transcript.reminder, in: window)?.press else { throw StoryFailure.modelMissing("the first window's dot") }
                press()
            },
            Expect("the first window's gone, the second's kept", found: { story in
                "\((try? Self.first(story)).map { Self.dots($0) }.map { "\($0)" } ?? "-") \((try? Self.second(story)).map { Self.dots($0) }.map { "\($0)" } ?? "-")"
            }) { story in
                try Self.first(story).2.reminder == nil && Self.dots(try Self.first(story)) == (false, false)
                    && Self.dots(try Self.second(story)) == (true, true)
            },
            Do("the second window's right dot clicked") { story in
                let (_, window, _) = try Self.second(story)
                guard let press = StoryElement(StoryID.Transcript.reminder, in: window)?.press else { throw StoryFailure.modelMissing("the second window's dot") }
                press()
            },
            Expect("the second window's dots gone") { story in
                try Self.second(story).2.reminder == nil && Self.dots(try Self.second(story)) == (false, false)
            },
            Do("the second window closed") { story in OpenSecondChat.window(story)?.close() },
        ]
    }
}

/// The line over a chat whose reminder is still to come takes no clicks or scrolls but its
/// Clear's: at its words, what a click or a wheel reaches is the transcript's scroll view.
final class ReminderBannerPassThrough: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    static let line = "Every word of this long answer runs the whole width of the column, under the reminder line too."
    override class var script: CLIScript {
        CLIScript(turns: [CLIScript.reply(Array(repeating: line, count: 40).joined(separator: "\n\n"))])
    }

    /// The views a click lands in at the line's middle and 200 pt below it, inner first.
    private static func hits(_ story: StoryContext) -> (center: String, below: String)? {
        guard let window = story.window, let content = window.contentView, let frame = StoryElement(StoryID.Transcript.reminderBanner)?.frame else { return nil }
        func hit(_ point: CGPoint) -> String {
            var names: [String] = []
            var view = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
            while let found = view, names.count < 5 {
                names.append(String(describing: type(of: found)))
                view = found.superview
            }
            return names.joined(separator: " < ")
        }
        return (hit(CGPoint(x: frame.midX, y: frame.midY)), hit(CGPoint(x: frame.midX, y: frame.midY - 200)))
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("write a lot"), TurnFinished(1), WaitIdle(),
            RemindStory.set(3600),
            WaitForElement(.id(StoryID.Transcript.reminderBanner)),
            // What a click or a wheel turn on the line's words reaches, as AppKit finds it: the
            // transcript's scroll view, as just below the line.
            Expect("the line's words pass clicks and scrolls to the transcript", found: { story in Self.hits(story).map { "\($0.center) | below: \($0.below)" } }) { story in
                Self.hits(story).map { $0.center.contains("HostingScrollView") && $0.below.contains("HostingScrollView") } == true
            },
            Expect("the reminder still to come") { story in try RemindStory.chat(story).reminder != nil },
            Snapshot("remind-banner-through"),
            ExpectElement(.id(StoryID.Transcript.reminderBanner.part(.cancel))),
            Press(.id(StoryID.Transcript.reminderBanner.part(.cancel))),
        ] + RemindStory.cleared()
    }
}

/// The owner asks for an ETA: once the answer ends, "Set a timer" under it; it sends the ask as
/// the owner's message and goes. A message that isn't an ETA question brings none; a message
/// sent while it shows takes it away.
final class SetTimerAfterETA: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript {
        CLIScript(turns: [
            CLIScript.reply("About ten minutes."), CLIScript.reply("Timer set."), CLIScript.reply("Hi."),
            CLIScript.reply("Two hours or so."), CLIScript.reply("Sure."),
        ])
    }

    private static var button: Locator { .id(StoryID.Composer.setTimer) }

    override func steps() -> [any Step] {
        super.steps() + (variant == .codex ? [
            // Codex reaches Kore (`kore_remind`) only in Full access.
            Do("Codex's Full access") { story in try story.activeChat().storySetMode("fullAccess") },
            Expect("Full access") { story in try story.activeChat().mode == "fullAccess" },
        ] : []) + [
            Send("what's the eta on the build?"),
            ExpectElement(Self.button, .absent),
            TurnFinished(1), WaitIdle(),
            ExpectElement(Self.button),
            Snapshot("set-timer"),
            Press(Self.button),
            Expect("its ask sent as the owner's message") { story in
                story.chatEvents(try story.activeChat()).contains { if case .userMessage(let text, _, _) = $0 { text == Chat.timerAsk } else { false } }
            },
            ExpectElement(Self.button, .absent),
            TurnFinished(2), WaitIdle(),
            ExpectElement(Self.button, .absent),
            Send("hello"), TurnFinished(3), WaitIdle(),
            ExpectElement(Self.button, .absent),
            Send("how long will the deploy take?"), TurnFinished(4), WaitIdle(),
            ExpectElement(Self.button),
            Send("never mind"),
            ExpectElement(Self.button, .absent),
            TurnFinished(5), WaitIdle(),
            ExpectElement(Self.button, .absent),
        ]
    }
}

/// Codex below Full access can't reach Kore to set its own reminder: "Set a timer" opens Remind me…
/// for the chat instead, and nothing is sent.
final class SetTimerCodexSandbox: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var variants: [Variant] { [.codex] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("About ten minutes.")]) }

    override func steps() -> [any Step] {
        super.steps() + [
            Expect("not in Full access") { story in try story.activeChat().mode != "fullAccess" },
            Send("how long until the tests finish?"), TurnFinished(1), WaitIdle(),
            ExpectElement(.id(StoryID.Composer.setTimer)),
            Press(.id(StoryID.Composer.setTimer)),
            WaitForElement(.id(StoryID.Ask.card)),
            Expect("Remind me… for this chat", found: { _ in "\(KoreAsk.storyOpen ?? "none") \(KoreAsk.storyPicks)" }) { _ in
                KoreAsk.storyOpen == "remind" && KoreAsk.storyPicks == RemindStory.picks
            },
            ExpectElement(.id(StoryID.Composer.setTimer), .absent),
            Snapshot("set-timer-sandbox"),
            Press(.id(StoryID.Ask.choice("30 min"))),
            ExpectElement(.id(StoryID.Ask.card), .absent),
            Expect("its reminder in 30 min, set by the owner") { story in
                guard let reminder = try story.activeChat().reminder else { return false }
                return abs(reminder.at.timeIntervalSinceNow - 1800) < 30 && reminder.setBy == .user
            },
            Expect("nothing sent: one message in the chat") { story in
                story.chatEvents(try story.activeChat()).filter { if case .userMessage = $0 { true } else { false } }.count == 1
            },
            ExpectElement(RemindStory.markLocator(.remindsIn)),
            Press(.id(StoryID.Transcript.reminderBanner.part(.cancel))),
        ] + RemindStory.cleared()
    }
}
