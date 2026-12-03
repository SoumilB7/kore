import Foundation
import KoreUI

// A folder's Info (the owner, 2026-12-04: "the ability to see its size"): the explorer's
// right-click on a folder, Info, one popup of facts that count up, then stop when it closes.
// On a box the box counts (`fs.usage`), the Mac only asks and shows.

/// Picks `title` in the popup up now.
private struct PickInfoItem: Step {
    let title: String
    var label: String { "Pick “\(title)”" }
    init(_ title: String) { self.title = title }

    func run(_ story: StoryContext) async throws {
        try await WaitForElement(.id(StoryID.Options.panel)).run(story)
        guard let index = StoryMenus.open.firstIndex(of: title) else {
            throw StoryFailure.expectation("“\(title)” in the menu (it has \(StoryMenus.open.filter { !$0.isEmpty }))")
        }
        try await Press(.id(StoryID.Options.item(index))).run(story)
    }
}

/// A Mac folder: its size, what it holds, its biggest entry, when it changed; Escape closes it.
final class FolderInfoMac: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var files: [(path: String, text: String)] {
        [("big/data.txt", String(repeating: "x", count: 40_000)), ("big/small.txt", "x\n"), ("big/inner/c.txt", "c\n"), ("z.txt", "z\n")]
    }

    override func steps() -> [any Step] {
        let lines: @MainActor @Sendable (StoryContext) -> String = { ($0.app.workspace?.storyFolderInfo ?? []).joined(separator: " | ") }
        return super.steps() + [
            ExplorerShown(),
            WaitForElement(.treeRow("big")),
            RightClick(.treeRow("big")),
            PickInfoItem("Info"),
            Until("counted", timeout: .seconds(10)) { $0.app.workspace?.storyFolderInfoDone == true },
            Expect("its facts, a line each", found: lines) { story in
                let said = story.app.workspace?.storyFolderInfo ?? []
                return said.contains { $0.hasPrefix("Size ") } && said.contains("Holds 3 files · 1 folder")
                    && said.contains { $0.hasPrefix("data.txt ") } && said.contains { $0.hasPrefix("Modified ") } && !said.contains("Counting…")
            },
            Snapshot("folder-info"),
            Key(.escape),
            Expect("closed, its count let go") { $0.app.workspace?.storyFolderInfoOpen == false },
        ]
    }
}

/// A box folder: the box counts it (`fs.usage`), its totals on the way, and the Mac shows them.
final class FolderInfoBox: Storyline {
    override class var tags: Set<Tag> { [.drive] }
    override class var variants: [Variant] { [.claude, .codex] }

    override func steps() -> [any Step] {
        let spec = DriveBoxSpec(
            alias: "info-box", folder: "/home/me/site",
            files: ["/home/me/site/src/app.swift": "let a = 1\n", "/home/me/site/src/lib/big.swift": String(repeating: "// x\n", count: 400),
                    "/home/me/site/notes.txt": "n\n"])
        let box: @MainActor @Sendable (StoryContext) -> ScriptedDriveBox = { driveBox($0, spec) }
        let lines: @MainActor @Sendable (StoryContext) -> String = { (try? box($0).workspace().storyFolderInfo.joined(separator: " | ")) ?? "none" }
        return [
            BoxStep("Open the box folder's window, linked") { try await box($0).open($0) },
            WaitForElement(.id(StoryID.Explorer.row("src"))),
            RightClick(.id(StoryID.Explorer.row("src"))),
            PickInfoItem("Info"),
            Until("counted by the box", timeout: .seconds(10)) { (try? box($0).workspace().storyFolderInfoDone) == true },
            Expect("asked of the box, its facts shown", found: lines) { story in
                let said = try box(story).workspace().storyFolderInfo
                return box(story).asked.contains("fs.usage /home/me/site/src")
                    && said.contains("Holds 2 files · 1 folder") && said.contains { $0.hasPrefix("lib ") } && !said.contains("Counting…")
            },
            Key(.escape),
            Expect("closed") { story in (try? box(story).workspace().storyFolderInfoOpen) == false },
        ]
    }
}
