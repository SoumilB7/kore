import AppKit
import Foundation
import KoreUI
import src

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

    static func mark(_ story: StoryContext, _ part: StoryID.Part, tab index: Int = 0) throws -> StoryID {
        StoryID.Tabs.tab(try tab(story, index).id).part(part)
    }

    static func markLocator(_ part: StoryID.Part, tab index: Int = 0) -> Locator {
        Locator("tab \(index + 1)'s \(part.rawValue)") { app in
            guard let tab = app.workspace?.tabs.dropFirst(index).first else { return .failure(LocatorMiss("no tab \(index + 1)")) }
            return .success(StoryID.Tabs.tab(tab.id).part(part))
        }
    }

    static func nameWidth(_ story: StoryContext) throws -> CGFloat? { StoryElement(try mark(story, .title))?.frame?.width }

    static let button = StoryID.Composer.reminder

    static func frames() -> (button: CGRect, box: CGRect, bar: CGRect)? {
        guard let button = StoryElement(button)?.frame, let box = StoryElement(StoryID.Composer.fieldBox)?.frame,
            let bar = StoryElement(StoryID.Composer.attach)?.frame
        else { return nil }
        return (button, box, bar)
    }

    static var outside: Expect {
        Expect("the hourglass 8 pt left of the composer, level with +", found: { _ in frames().map { "\($0)" } }) { _ in
            guard let (button, box, bar) = frames() else { return false }
            return abs(box.minX - button.maxX - 8) < 0.5 && button.width >= 27.5 && abs(button.height - 28) < 0.5 && abs(button.midY - bar.midY) < 0.5
        }
    }

    static var inBar: Expect {
        Expect("the hourglass in the bar, in its 28 pt slot before +", found: { _ in frames().map { "\($0)" } }) { _ in
            guard let (button, box, bar) = frames() else { return false }
            return button.minX >= box.minX && abs(button.maxX - bar.minX) < 0.5 && abs(button.width - 28) < 0.5 && abs(button.midY - bar.midY) < 0.5
        }
    }

    static func pinned(lines: Int, inside: Bool = false) -> [any Step] {
        [
            Do("a draft of \(lines) lines") { story in try story.activeChat().draft = (1...lines).map { "line \($0) of a long draft" }.joined(separator: "\n") },
            Until("the composer grown", timeout: .seconds(5)) { _ in (StoryElement(StoryID.Composer.fieldBox)?.frame?.height ?? 0) > 80 },
            inside ? inBar : outside,
            Snapshot(inside ? "hourglass-narrow-\(lines)-lines" : "hourglass-\(lines)-lines"),
            Do("the draft cleared") { story in try story.activeChat().draft = "" },
            Until("the composer back to one line", timeout: .seconds(5)) { _ in (StoryElement(StoryID.Composer.fieldBox)?.frame?.height ?? 999) < 70 },
            inside ? inBar : outside,
        ]
    }

    static func above(_ popup: StoryID) -> Expect {
        Expect("the popup upward from 8 pt above the composer, its left edge on the hourglass's", found: { _ in
            "\(String(describing: StoryElement(popup)?.frame)) over \(String(describing: frames()))"
        }) { _ in
            guard let card = StoryElement(popup)?.frame, let (button, box, _) = frames() else { return false }
            return abs(card.minX - button.minX) < 1 && abs(card.minY - (box.maxY + 8)) < 1.5
        }
    }

    static var openPopup: [any Step] {
        [
            ExpectElement(.id(button.part(.remindsIn)), .absent),
            Press(.id(button)),
            WaitForElement(.id(StoryID.Ask.card)),
            Expect("the reminder's popup, its picks \(picks.joined(separator: " · "))", found: { _ in "\(KoreAsk.storyOpen ?? "none") \(KoreAsk.storyPicks)" }) { _ in
                KoreAsk.storyOpen == "remind" && KoreAsk.storyPicks == picks && KoreAsk.storyChoices == ["Cancel", "Set"]
            },
            above(StoryID.Ask.card),
        ]
    }

    static func set(_ seconds: TimeInterval, note: String? = nil, tab index: Int = 0) -> Do {
        Do("A reminder on tab \(index + 1)'s chat in \(Int(seconds)) s") { story in
            try chat(story, index).remind(at: Date().addingTimeInterval(seconds), note: note, by: .user)
        }
    }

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
            ExpectElement(.id(button.part(.remindsIn)), .absent),
            ExpectElement(.id(button.part(.reminder)), .absent),
        ]
    }

    static func buttonRow(_ row: @escaping @MainActor (Chat) -> String) -> [any Step] {
        [
            Press(.id(button)),
            WaitForElement(.id(StoryID.Options.panel)),
            Expect("the hourglass's one row", found: { _ in "\(StoryMenus.open)" }) { story in
                StoryMenus.open == [row(try chat(story))]
            },
            above(StoryID.Options.panel),
        ]
    }

    static func pendingRow(_ chat: Chat) -> String { "Back to this at \(chat.reminder.map { ChatReminders.when($0.at) } ?? "-") · Clear" }
}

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

final class ReminderFromButton: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready.")]) }

    private final class Width { var name: CGFloat = 0; var box: CGFloat = 0 }

    private static func widths(_ story: StoryContext) throws -> (name: CGFloat, box: CGFloat)? {
        guard let name = try RemindStory.nameWidth(story), let box = StoryElement(StoryID.Composer.fieldBox)?.frame?.width else { return nil }
        return (name, box)
    }

    private static var same: Expect {
        Expect("the tab's name and the composer as wide as before", found: { story in
            "\(String(describing: try? widths(story))) vs \(story.stash(Width.self) { Width() }.name), \(story.stash(Width.self) { Width() }.box)"
        }) { story in
            guard let now = try widths(story) else { return false }
            let was = story.stash(Width.self) { Width() }
            return abs(now.name - was.name) < 0.5 && abs(now.box - was.box) < 0.5
        }
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("hello"), TurnFinished(1), WaitIdle(),
            ExpectElement(.id(StoryID.Transcript.reminderBanner), .absent),
            ExpectElement(RemindStory.markLocator(.remindsIn), .absent),
            ExpectElement(.id(RemindStory.button)),
            RemindStory.outside,
            Do("the tab's name and the composer's widths noted") { story in
                guard let now = try Self.widths(story) else { throw StoryFailure.modelMissing("the tab's name or the composer") }
                let width = story.stash(Width.self) { Width() }
                (width.name, width.box) = now
            },
            Snapshot("composer-none"),
        ] + RemindStory.pinned(lines: 4) + RemindStory.pinned(lines: 12) + [
            RightClick(.tab(1)), MenuWithoutReminder(),
        ] + RemindStory.openPopup + [
            Snapshot("remind-popup"),
            Press(.id(StoryID.Ask.choice("1 h"))),
            ExpectElement(.id(StoryID.Ask.card), .absent),
            Expect("an hour from now, set by the owner", found: { story in "\(String(describing: try? RemindStory.chat(story).reminder))" }) { story in
                guard let reminder = try RemindStory.chat(story).reminder else { return false }
                return abs(reminder.at.timeIntervalSinceNow - 3600) < 30 && reminder.setBy == .user && reminder.note == nil
            },
            ExpectElement(RemindStory.markLocator(.remindsIn)),
            ExpectElement(.id(RemindStory.button.part(.remindsIn))),
            ExpectElement(.id(RemindStory.button.part(.reminder)), .absent),
            Expect("the time left, 1h, on the hourglass and where the logo was") { story in try RemindStory.chat(story).reminderLeft == "1h" },
            RemindStory.outside,
            Self.same,
            Expect("its hover says when", found: { story in ChatReminders.tip(try? RemindStory.chat(story)) }) { story in
                ChatReminders.tip(try RemindStory.chat(story))?.hasPrefix("Reminds you at ") == true
            },
            ExpectElement(.id(StoryID.Transcript.reminderBanner)),
            ExpectElement(.id(StoryID.Transcript.reminder), .absent),
            Snapshot("composer-pending"),
            RightClick(.tab(1)), MenuWithoutReminder(),
        ] + RemindStory.buttonRow(RemindStory.pendingRow) + [
            Snapshot("composer-pending-row"),
            Key(.escape),
            ExpectElement(.id(StoryID.Options.panel), .absent),
            Expect("still set") { story in try RemindStory.chat(story).reminder != nil },
            Do("ten minutes from now") { story in try RemindStory.chat(story).remind(at: Date().addingTimeInterval(10 * 60 - 5), by: .user) },
            Until("10m on the hourglass", timeout: .seconds(5)) { story in try RemindStory.chat(story).reminderLeft == "10m" },
            ExpectElement(.id(RemindStory.button.part(.remindsIn))),
            RemindStory.outside,
            Expect("the square wider for 10m", found: { _ in StoryElement(RemindStory.button.part(.remindsIn))?.frame.map { "\($0)" } }) { _ in
                (StoryElement(RemindStory.button.part(.remindsIn))?.frame?.width ?? 0) > 16
            },
            Self.same,
            Snapshot("composer-pending-10m"),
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
            ExpectElement(.id(RemindStory.button.part(.remindsIn))),
            RemindStory.due(),
            ExpectElement(RemindStory.markLocator(.reminder)),
            ExpectElement(RemindStory.markLocator(.remindsIn), .absent),
            ExpectElement(.id(RemindStory.button.part(.reminder))),
            ExpectElement(.id(RemindStory.button.part(.remindsIn)), .absent),
            ExpectElement(.id(StoryID.Transcript.reminder)),
            ExpectElement(.id(StoryID.Transcript.reminderBanner), .absent),
            Expect("the dots' hover is its note") { story in ChatReminders.tip(try RemindStory.chat(story)) == "check the deploy" },
            RemindStory.outside,
            Self.same,
            Snapshot("composer-due"),
            RightClick(.tab(1)), MenuWithoutReminder(),
            Press(.tab(1)), WaitIdle(),
            Expect("still due") { story in try RemindStory.chat(story).reminderDue },
        ] + RemindStory.buttonRow { _ in "check the deploy · Clear" } + [
            PickOptionStarting("check the deploy"),
        ] + RemindStory.cleared() + [
            ExpectElement(.id(RemindStory.button)),
        ]
    }
}

struct MenuWithoutReminder: Step {
    var label: String { "The tab's menu has no reminder row" }

    func run(_ story: StoryContext) async throws {
        try await WaitForElement(.id(StoryID.Options.panel)).run(story)
        let rows = StoryMenus.open.filter { !$0.isEmpty }
        guard rows.contains("Rename…"), !rows.contains(where: { $0.hasPrefix("Remind") }) else {
            throw StoryFailure.expectation("a chat's menu without a reminder row (it has \(rows))")
        }
        for _ in 0..<3 where StoryElement(StoryID.Options.panel) != nil {
            try await Key(.escape).run(story)
            try? await story.until("the menu closed", timeout: .seconds(1)) { StoryElement(StoryID.Options.panel) == nil }
        }
        try await ExpectElement(.id(StoryID.Options.panel), .absent).run(story)
    }
}

final class ReminderClearDotsAndSend: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready."), CLIScript.reply("Welcome back.")]) }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("hello"), TurnFinished(1), WaitIdle(),
            RemindStory.set(1), RemindStory.due(),
            ExpectElement(RemindStory.markLocator(.reminder)),
            ExpectElement(.id(RemindStory.button.part(.reminder))),
        ] + RemindStory.buttonRow { _ in "Reminder · Clear" } + [
            PickOptionStarting("Reminder · Clear"),
        ] + RemindStory.cleared() + [
            RemindStory.set(1), RemindStory.due(),
            Press(.id(StoryID.Transcript.reminder)),
        ] + RemindStory.cleared() + [
            RemindStory.set(1), RemindStory.due(),
            ExpectElement(.id(StoryID.Transcript.reminder)),
            Send("back"), TurnFinished(2),
        ] + RemindStory.cleared()
    }
}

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

final class ReminderNarrow: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var needs: Needs { Needs(window: NarrowTabs.size) }

    private final class Hidden { var id: UUID? }

    private static var hiddenWithReminder: Locator {
        Locator("a hidden row with a reminder") { app in
            guard let tab = app.workspace?.tabs.first(where: { $0.chat?.reminder != nil && StoryElement(StoryID.Titlebar.hiddenTab($0.id)) != nil }) else {
                return .failure(LocatorMiss("no hidden row with a reminder"))
            }
            return .success(StoryID.Titlebar.hiddenTab(tab.id))
        }
    }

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
            RightClick(.id(StoryID.Titlebar.tabName)), MenuWithoutReminder(),
            RemindStory.inBar,
            Snapshot("remind-narrow-none"),
        ] + RemindStory.pinned(lines: 4, inside: true) + RemindStory.openPopup + [
            Press(.id(StoryID.Ask.choice("2 h"))),
            ExpectElement(.id(StoryID.Ask.card), .absent),
            ExpectElement(.id(RemindStory.button.part(.remindsIn))),
            RemindStory.inBar,
            Snapshot("remind-narrow-set"),
            Do("ten minutes from now") { story in try RemindStory.chat(story).remind(at: Date().addingTimeInterval(10 * 60 - 5), by: .user) },
            Until("10m on the hourglass", timeout: .seconds(5)) { story in try RemindStory.chat(story).reminderLeft == "10m" },
            RemindStory.inBar,
            Snapshot("remind-narrow-10m"),
            Do("back to two hours") { story in try RemindStory.chat(story).remind(at: Date().addingTimeInterval(2 * 3600 - 5), by: .user) },
            RightClick(.id(StoryID.Titlebar.tabName)), MenuWithoutReminder(),
            Press(.id(StoryID.Titlebar.overflow)),
            WaitForElement(.id(StoryID.Titlebar.hiddenTabs)),
            Do("a hidden tab picked") { story in
                guard let workspace = story.app.workspace,
                    let tab = workspace.tabs.first(where: { StoryElement(StoryID.Titlebar.hiddenTab($0.id)) != nil })
                else { throw StoryFailure.modelMissing("a hidden tab's row") }
                story.stash(Hidden.self) { Hidden() }.id = tab.id
                tab.chat?.remind(at: Date().addingTimeInterval(45 * 60))
            },
            Expect("the hidden row's time left, 45m", found: { story in "\(String(describing: StoryElement((try? Self.hiddenRow(story))?.part(.remindsIn) ?? StoryID.Titlebar.hiddenTabs)))" }) { story in
                StoryElement(try Self.hiddenRow(story).part(.remindsIn)) != nil
            },
            Snapshot("remind-narrow-row"),
            RightClick(Self.hiddenWithReminder), MenuWithoutReminder(),
            CloseHiddenTabs(),
            ExpectElement(.id(StoryID.Titlebar.tabName.part(.remindsIn))),
            Expect("the name's time left, 2h") { story in try RemindStory.chat(story).reminderLeft == "2h" },
            ExpectElement(.id(StoryID.Titlebar.overflow.part(.reminder)), .absent),
            Snapshot("remind-narrow-name"),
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
            ExpectElement(.id(RemindStory.button.part(.reminder))),
            RemindStory.inBar,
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
            Snapshot("remind-narrow-cleared"),
        ]
    }
}

struct CloseHiddenTabs: Step {
    var label: String { "Close the hidden tabs" }

    func run(_ story: StoryContext) async throws {
        if StoryElement(StoryID.Titlebar.hiddenTabs) != nil { try await Key(.escape).run(story) }
        try await ExpectElement(.id(StoryID.Titlebar.hiddenTabs), .absent).run(story)
    }
}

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

    private static func dots(_ side: (Workspace, NSWindow, Chat)) -> (tab: Bool, right: Bool) {
        let (workspace, window, _) = side
        let tab = workspace.tabs.first.map { StoryElement(StoryID.Tabs.tab($0.id).part(.reminder), in: window) != nil } ?? false
        let right = StoryElement(StoryID.Transcript.reminder, in: window) != nil
        let hourglass = StoryElement(StoryID.Composer.reminder.part(.reminder), in: window) != nil
        return (tab, right && hourglass)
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

final class ReminderBannerPassThrough: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    static let line = "Every word of this long answer runs the whole width of the column, under the reminder line too."
    override class var script: CLIScript {
        CLIScript(turns: [CLIScript.reply(Array(repeating: line, count: 40).joined(separator: "\n\n"))])
    }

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
