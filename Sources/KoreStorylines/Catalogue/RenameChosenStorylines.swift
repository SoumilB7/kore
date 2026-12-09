import AppKit
import KoreUI
import KoreModel

// A rename field opens with the name chosen (the owner, 2026-12-04: "the name should be selected
// so that I can directly click rename and type"): Rename, then type, and what's typed is the new
// name, no ⌘A between. A file keeps its extension; a folder's whole name goes.

/// What the field with the keys has chosen, as the person sees it.
@MainActor private func chosen(_ story: StoryContext) -> String? {
    // A box's window is its own: whichever window's field has the keys, the key one first.
    for window in [NSApp.keyWindow, story.window] + NSApp.windows {
        if let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor {
            return (editor.string as NSString).substring(with: editor.selectedRange())
        }
    }
    return nil
}

/// The field shows `name` chosen, nothing more or less: typing replaces it.
private struct Chosen: Step {
    let name: @MainActor @Sendable (StoryContext) -> String?
    let said: String
    var label: String { "\(said) chosen in the field" }
    init(_ name: String) {
        self.name = { _ in name }
        said = "“\(name)”"
    }
    init(_ said: String, _ name: @escaping @MainActor @Sendable (StoryContext) -> String?) {
        self.name = name
        self.said = said
    }

    func run(_ story: StoryContext) async throws {
        let name = name
        try await Expect("\(said) chosen", found: { "\(chosen($0).map { "“\($0)”" } ?? "no field") of \(name($0) ?? "nothing")" }) {
            chosen($0) != nil && chosen($0) == name($0)
        }.run(story)
    }
}

/// The explorer on the Mac: a file's name without its extension, a folder's whole name.
final class RenameChosenExplorer: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var files: [(path: String, text: String)] { [("notes.md", "n\n"), ("docs/a.txt", "a\n")] }

    override func steps() -> [any Step] {
        let has: @MainActor @Sendable (StoryContext, String) -> Bool = { $0.app.workspace?.storyHasFile($1) == true }
        return super.steps() + [
            ExplorerShown(),
            WaitForElement(.treeRow("notes.md")),
            TreeMenuItem("notes.md", "Rename…"),
            WaitForFocus(.id(StoryID.Explorer.namefield)),
            Chosen("notes"),
            TypeText("plan"), Key(.returnKey),
            Expect("renamed as typed, its extension kept") { has($0, "plan.md") && !has($0, "notes.md") },
            TreeMenuItem("docs", "Rename…"),
            WaitForFocus(.id(StoryID.Explorer.namefield)),
            Chosen("docs"),
            TypeText("papers"), Key(.returnKey),
            Expect("the folder renamed as typed") { has($0, "papers/a.txt") && !has($0, "docs/a.txt") },
        ]
    }
}

/// A box's explorer: the same, renamed on the box.
final class RenameChosenBox: Storyline {
    override class var tags: Set<Tag> { [.drive] }
    override class var variants: [Variant] { [.claude, .codex] }

    override func steps() -> [any Step] {
        let folder = "/home/me/notes"
        let spec = DriveBoxSpec(alias: "rename-box", folder: folder, files: [folder + "/notes.md": "n\n", folder + "/docs/a.txt": "a\n"])
        let box: @MainActor @Sendable (StoryContext) -> ScriptedDriveBox = { driveBox($0, spec) }
        let asked: @MainActor @Sendable (StoryContext) -> String? = { box($0).asked.joined(separator: " | ") }
        return [
            BoxStep("Open the box folder's window, linked") { try await box($0).open($0) },
            WaitForElement(.id(StoryID.Explorer.row("notes.md"))),
            RightClick(.id(StoryID.Explorer.row("notes.md"))), PickOption("Rename…"),
            WaitForFocus(.id(StoryID.Explorer.namefield)),
            Chosen("notes"),
            TypeText("plan"), Key(.returnKey),
            Expect("renamed on the box as typed, its extension kept", found: asked) {
                box($0).asked.contains("fs.rename \(folder)/notes.md → \(folder)/plan.md")
            },
            WaitForElement(.id(StoryID.Explorer.row("docs"))),
            RightClick(.id(StoryID.Explorer.row("docs"))), PickOption("Rename…"),
            WaitForFocus(.id(StoryID.Explorer.namefield)),
            Chosen("docs"),
            TypeText("papers"), Key(.returnKey),
            Expect("the folder renamed on the box as typed", found: asked) {
                box($0).asked.contains("fs.rename \(folder)/docs → \(folder)/papers")
            },
        ]
    }
}

/// A chat's names: its tab's Rename… (Kore's question) and its row in History.
final class RenameChosenChat: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }
    static let session = "d71e-0009"

    override func steps() -> [any Step] {
        let title: @MainActor @Sendable (StoryContext) -> String? = { $0.app.workspace?.tabs.first?.title }
        let row = StoryID.History.row(Self.session)
        let named: @MainActor @Sendable (StoryContext) -> String? = { story in
            story.app.workspace?.storyHistory.first { $0.id == Self.session }?.title
        }
        return super.steps() + [
            RightClick(.tab(1)), PickOption("Rename…"),
            WaitForFocus(.id(StoryID.Ask.field)),
            Chosen("the tab's name", title),
            TypeText("Plan"), Key(.returnKey),
            Expect("the tab renamed as typed", found: title) { title($0) == "Plan" },
            PutHistoryChat(session: Self.session, title: "Old name"),
            Press(.id(StoryID.Titlebar.history)),
            WaitForElement(.id(row), timeout: .seconds(15)),
            RightClick(.id(row)), DriveMenuPick("Rename…"),
            WaitForFocus(.id(StoryID.History.rename(Self.session).part(.field))),
            Chosen("Old name"),
            TypeText("New name"), Key(.returnKey),
            Expect("History's row renamed as typed", found: named) { named($0) == "New name" },
        ]
    }
}

/// A terminal's name, and a tab group's: its chip's right-click opens with the name chosen.
final class RenameChosenTerminalAndGroup: TabGroupStoryline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        let terminal: @MainActor @Sendable (StoryContext) -> String? = { $0.app.workspace?.storyTerminalTitle }
        let group: @MainActor @Sendable (StoryContext) -> String? = { try? TabGroupProbe.group($0).name }
        return super.steps() + [
            Do("Use an isolated shell home") { try $0.app.workspace?.storyPrepareTerminals() },
            Key(.ctrl("`")),
            Expect("the shell owns focus") { $0.app.workspace?.storyTerminal.focused == true },
            Press(.id(StoryID.Terminal.rename)), WaitForFocus(.id(StoryID.Terminal.nameField)),
            Chosen("the terminal's name", terminal),
            TypeText("API server"), Key(.returnKey),
            Expect("the terminal renamed as typed", found: terminal) { terminal($0) == "API server" },
            Key(.ctrl("`")),
            DwellDrop(tab: 3, onto: 1),
            WaitForFocus(.id(StoryID.TabGroups.name)),
            TypeText("Release"), Key(.returnKey),
            ExpectElement(.id(StoryID.TabGroups.popup), .absent),
            RightClickChip(),
            WaitForFocus(.id(StoryID.TabGroups.name)),
            Chosen("Release"),
            TypeText("Ship"),
            Expect("the group renamed as typed", found: group) { group($0) == "Ship" },
            Key(.returnKey),
        ]
    }
}
