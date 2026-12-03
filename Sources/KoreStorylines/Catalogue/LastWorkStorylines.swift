import AppKit
import HostClient
import KoreCore
import KoreUI
import src

// A folder's last work (the owner, 2026-12-04): a folder's right-click starts with "Last work —
// <chat> · 2h ago" when a chat edited a file in it or under it, and the row opens that chat:
// its tab, else from History. Edits only: a command's files never count.

/// The open menu's row for last work, if it has one.
@MainActor private func lastWorkRow() -> String? { StoryMenus.open.first { $0.hasPrefix("Last work") } }

/// The chat noted as it edited: its id and CLI.
private final class LastWorkNoted {
    var session = ""
    var cli = ""
}

/// This Mac: a chat edits `src/app.swift` (and makes `cmd/x.txt` with a command). `src` and the
/// folder name the chat, `cmd` nothing; the row opens its tab from another tab, and opens it from
/// History once its tab has closed.
final class LastWorkMac: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .files] }
    override class var script: CLIScript {
        CLIScript(turns: [[
            .startTurn, .fileEdit(path: "src/app.swift", content: "let app = 1\n"), .bash("mkdir -p cmd && echo x > cmd/x.txt"),
            .finishTurn(.completed),
        ]])
    }

    override func steps() -> [any Step] {
        let session: @MainActor @Sendable (StoryContext) -> String? = { try? $0.activeChat().listedId }
        let noted: @MainActor @Sendable (StoryContext) -> LastWorkNoted = { $0.stash(LastWorkNoted.self) { LastWorkNoted() } }
        let kept: @MainActor @Sendable (StoryContext) -> String = { story in
            let named: (String) -> String = { under in LastWork.storyEntry(story.folder.path + under).map { "\($0.chat) \($0.cli) in \($0.folder)" } ?? "none" }
            return "noted \(noted(story).session) \(noted(story).cli); src \(named("/src")); top \(named("")); cmd \(named("/cmd"))"
        }
        let open: @MainActor @Sendable (StoryContext) -> Bool = { story in
            story.app.workspace?.activeTab.chat.map { $0.listedId == noted(story).session || $0.resumedId == noted(story).session } == true
        }
        return super.steps() + [
            Send("Edit the app"), TurnFinished(1), WaitIdle(),
            Do("Note the chat") { story in
                noted(story).session = session(story) ?? ""
                noted(story).cli = try story.activeChat().provider.id
            },
            Expect("the edit names the chat for src and the folder; the command, nothing", found: kept) { story in
                let src = LastWork.storyEntry(story.folder.path + "/src"), top = LastWork.storyEntry(story.folder.path)
                return src?.chat == noted(story).session && src?.cli == noted(story).cli && top?.chat == src?.chat
                    && src.map { URL(fileURLWithPath: $0.folder).resolvingSymlinksInPath().path } == story.folder.resolvingSymlinksInPath().path
                    && LastWork.storyEntry(story.folder.path + "/cmd") == nil
            },
            ExplorerShown(),
            WaitForElement(.treeRow("src")), WaitForElement(.treeRow("cmd")),
            RightClick(.treeRow("src")), WaitForElement(.id(StoryID.Options.panel)),
            Expect("its first row: the chat, as its tab names it, just now", found: { _ in StoryMenus.open.joined(separator: " | ") }) { story in
                let title = try story.activeChat().title
                return StoryMenus.open.first == "Last work — \(title) · just now"
            },
            Snapshot("last-work-row"),
            Key(.escape),
            RightClick(.treeRow("cmd")), WaitForElement(.id(StoryID.Options.panel)),
            Expect("a command's folder has no row", found: { _ in StoryMenus.open.joined(separator: " | ") }) { _ in lastWorkRow() == nil },
            Key(.escape),
            // Its tab, from another.
            Command(.newTab),
            Expect("another tab in front") { !open($0) },
            RightClick(.treeRow("src")), PickOptionStarting("Last work"),
            Expect("the row brought its tab to the front") { open($0) },
            // Its tab closed: from History.
            Command(.closeTab),
            Expect("its tab closed") { story in story.app.workspace?.tabs.contains { $0.chat?.listedId == noted(story).session } == false },
            RightClick(.treeRow("src")), PickOptionStarting("Last work"),
            Expect("the row opened it again from History", timeout: .seconds(10)) { open($0) },
        ]
    }
}

/// A box: the box keeps its own last work (`fs.work`), the Mac asks as the menu opens and shows
/// the box's answer: its chat's title then, and when; the row opens that chat's tab. A folder the
/// box has none for has no row.
final class LastWorkBox: Storyline {
    override class var tags: Set<Tag> { [.drive] }
    override class var variants: [Variant] { [.claude, .codex] }

    override func steps() -> [any Step] {
        let folder = "/home/me/site"
        let box: @MainActor @Sendable (StoryContext) -> ScriptedDriveBox = { story in
            let cli = story.variant == .codex ? "codex" : "claude"
            // A box each: the Mac keeps a box's answer a moment, and the variants run back to back.
            let seen = LastWorkSeen(chat: "c_tidy", cli: cli, title: "Tidy the box", at: Int64(Date().timeIntervalSince1970) - 7300)
            return driveBox(story, DriveBoxSpec(
                alias: "work-box-" + cli, folder: folder, dirs: [folder + "/docs"], files: [folder + "/src/app.swift": "let a = 1\n"],
                chats: [DriveBoxChat(id: "c_tidy", title: "Tidy the box")], work: [folder + "/src": seen]))
        }
        let menu: @MainActor @Sendable (StoryContext) -> String = { _ in StoryMenus.open.joined(separator: " | ") }
        let chosen: @MainActor @Sendable (StoryContext) -> String? = { story in
            (try? box(story).workspace())?.storyActiveBoxChat
        }
        return [
            BoxStep("Open the box folder's window, linked") { try await box($0).open($0) },
            WaitForElement(.id(StoryID.Explorer.row("src"))),
            RightClick(.id(StoryID.Explorer.row("src"))), WaitForElement(.id(StoryID.Options.panel)),
            Until("the box's answer atop the menu", timeout: .seconds(10)) { _ in StoryMenus.open.first == "Last work — Tidy the box · 2h ago" },
            Expect("asked of the box", found: { box($0).asked.joined(separator: " | ") }) { box($0).asked.contains("fs.work \(folder)/src") },
            Key(.escape),
            RightClick(.id(StoryID.Explorer.row("docs"))), WaitForElement(.id(StoryID.Options.panel)),
            Until("the box asked about docs", timeout: .seconds(5)) { box($0).asked.contains("fs.work \(folder)/docs") },
            Expect("no row where the box has none", found: menu) { _ in lastWorkRow() == nil },
            Key(.escape),
            BoxStep("A new tab in front in the box window") { story in try box(story).workspace().storyNewTab() },
            Expect("not the chat's tab", found: chosen) { chosen($0) != "c_tidy" },
            RightClick(.id(StoryID.Explorer.row("src"))), PickOptionStarting("Last work"),
            Expect("the row brought the box chat's tab to the front", found: chosen) { chosen($0) == "c_tidy" },
        ]
    }
}
