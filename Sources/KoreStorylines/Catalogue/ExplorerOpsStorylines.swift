import AppKit
import KoreUI

@MainActor final class Confirms {
    var asked: [String] = []
    func install(_ story: StoryContext) {
        StorylineSeams.confirm = { [self] what in asked.append(what); return true }
        story.atFinish { StorylineSeams.confirm = nil }
    }
    func remove() { StorylineSeams.confirm = nil }
}

struct TreeMenuItem: Step {
    let row: String
    let title: String
    let target: Locator?
    let opened: Bool
    var label: String { "“\(title)” on “\(row)”" }
    init(_ row: String, _ title: String, on target: Locator? = nil, opened: Bool = false) {
        self.row = row
        self.title = title
        self.target = target
        self.opened = opened
    }

    func run(_ story: StoryContext) async throws {
        if !opened {
            try await RightClick(target ?? .treeRow(row)).run(story)
            try await WaitForElement(.id(StoryID.Options.panel)).run(story)
        }
        guard let index = story.app.workspace?.storyTreeMenuIndex(row, title) else {
            throw StoryFailure.other("no “\(title)” in the menu on “\(row)”")
        }
        let item = Locator.id(StoryID.Options.item(index))
        if index > 6 { try await Scroll(item, to: .by(CGFloat(index - 4) * 26)).run(story) }
        try await Press(item).run(story)
    }
}

@MainActor private func chosen(_ story: StoryContext) -> [String] { story.app.workspace?.storyTreeChosen ?? [] }

final class ExplorerMultiSelect: FilesStoryline {
    override class var tags: Set<Tag> { [.files, .gate] }
    override class var files: [(path: String, text: String)] {
        ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "dest/keep.txt"].map { ($0, $0 + "\n") }
    }
    private let confirms = Confirms()

    override func steps() -> [any Step] {
        super.steps() + [
            Do("answer confirmations") { [confirms] story in confirms.install(story) },
            Command(.toggleExplorer),
            WaitForElement(.treeRow("e.txt")),
            Click(.treeRow("a.txt")),
            Click(.treeRow("c.txt"), modifiers: .command),
            Expect("⌘-click chose a and c", found: { chosen($0).joined(separator: ", ") }) { chosen($0) == ["a.txt", "c.txt"] },
            Click(.treeRow("b.txt")),
            Click(.treeRow("d.txt"), modifiers: .shift),
            Expect("⇧-click chose b to d", found: { chosen($0).joined(separator: ", ") }) { chosen($0) == ["b.txt", "c.txt", "d.txt"] },
            Key(KeyChord(.down, .shift)),
            Expect("⇧↓ grew it to e", found: { chosen($0).joined(separator: ", ") }) { chosen($0) == ["b.txt", "c.txt", "d.txt", "e.txt"] },
            Key(KeyChord(.up, .shift)),
            Expect("⇧↑ shrank it back", found: { chosen($0).joined(separator: ", ") }) { chosen($0) == ["b.txt", "c.txt", "d.txt"] },
            Snapshot("explorer-three-chosen"),
            Key(KeyChord(.backspace, .command)),
            Expect("one question, three trashed", found: { [confirms] _ in confirms.asked.joined(separator: ", ") }) { [confirms] story in
                confirms.asked == ["trash"] && ["b.txt", "c.txt", "d.txt"].allSatisfy { story.app.workspace?.storyHasFile($0) == false }
            },
            Do("⌘Z") { $0.app.workspace?.storyUndo() },
            Expect("⌘Z brought all three back") { story in ["b.txt", "c.txt", "d.txt"].allSatisfy { story.app.workspace?.storyHasFile($0) == true } },
            WaitForElement(.treeRow("b.txt")),
            Click(.treeRow("a.txt")),
            Click(.treeRow("b.txt"), modifiers: .command),
            Expect("a and b chosen", found: { chosen($0).joined(separator: ", ") }) { chosen($0) == ["a.txt", "b.txt"] },
            Do("drag them on dest") { $0.app.workspace?.storyTreeDragChosen(into: "dest") },
            Expect("both moved with one question", found: { [confirms] _ in confirms.asked.joined(separator: ", ") }) { [confirms] story in
                guard let w = story.app.workspace, w.storyTreeSettled else { return false }
                return confirms.asked == ["trash", "move"] && w.storyHasFile("dest/a.txt") && w.storyHasFile("dest/b.txt")
                    && !w.storyHasFile("a.txt") && !w.storyHasFile("b.txt")
            },
            Key(.escape),
            Expect("Esc leaves one row chosen") { chosen($0).count <= 1 },
            Do("stop answering") { [confirms] _ in confirms.remove() },
        ]
    }
}

final class ExplorerFileOps: FilesStoryline {
    override class var tags: Set<Tag> { [.files, .gate] }
    override class var files: [(path: String, text: String)] {
        [("a.txt", "a\n"), ("b.txt", "b\n"), ("zeta.txt", "z\n"), ("dest/keep.txt", "k\n"), ("deep/inner/x.txt", "x\n")]
    }
    private let confirms = Confirms()
    private static let outside = FileManager.default.temporaryDirectory.appendingPathComponent("kore-outside-\(UUID().uuidString).txt")

    override func steps() -> [any Step] {
        super.steps() + [
            Do("answer confirmations, and a file outside the folder") { [confirms] story in
                confirms.install(story)
                try "outside\n".write(to: Self.outside, atomically: true, encoding: .utf8)
            },
            Command(.toggleExplorer),
            WaitForElement(.treeRow("zeta.txt")),
            TreeMenuItem("a.txt", "Copy"),
            TreeMenuItem("a.txt", "Paste"),
            Expect("pasted as “a copy.txt”") { $0.app.workspace?.storyHasFile("a copy.txt") == true },
            TreeMenuItem("a copy.txt", "Cut"),
            TreeMenuItem("dest", "Paste"),
            Expect("cut and pasted into dest") { s in
                s.app.workspace?.storyHasFile("dest/a copy.txt") == true && s.app.workspace?.storyHasFile("a copy.txt") == false
                    && s.app.workspace?.storyTreeSettled == true
            },
            Do("⌘Z") { $0.app.workspace?.storyUndo() },
            Expect("⌘Z put it back") { s in
                s.app.workspace?.storyHasFile("a copy.txt") == true && s.app.workspace?.storyHasFile("dest/a copy.txt") == false
            },
            TreeMenuItem("b.txt", "Duplicate"),
            Expect("duplicated as “b copy.txt”") { $0.app.workspace?.storyHasFile("b copy.txt") == true },
            TreeMenuItem("b copy.txt", "Rename…"),
            WaitForFocus(.id(StoryID.Explorer.namefield)),
            Key(.cmd("a")),
            TypeText("renamed.txt"),
            Key(.returnKey),
            Expect("renamed") { $0.app.workspace?.storyHasFile("renamed.txt") == true },
            Do("⌘Z") { $0.app.workspace?.storyUndo() },
            Expect("⌘Z undid the rename") { s in
                s.app.workspace?.storyHasFile("b copy.txt") == true && s.app.workspace?.storyHasFile("renamed.txt") == false
            },
            Do("⇧⌘Z") { $0.app.workspace?.storyRedo() },
            Expect("⇧⌘Z did it again") { $0.app.workspace?.storyHasFile("renamed.txt") == true },
            TreeMenuItem("dest", "Open in Terminal"),
            Expect("a shell started in dest", found: { $0.app.workspace?.storyTerminalFolder ?? "none" }) { s in
                s.app.workspace?.storyTerminalFolder?.hasSuffix("/dest") == true
            },
            TreeMenuItem("deep", "Find in Folder…"),
            Expect("Search's include is ./deep/**", found: { $0.app.workspace?.storySearchInclude ?? "none" }) {
                $0.app.workspace?.storySearchInclude == "./deep/**"
            },
            Command(.toggleExplorer),
            WaitForElement(.treeRow("a.txt")),
            Click(.treeRow("dest")),
            Expect("the tree has the keys") { $0.app.workspace?.storyTreeHasKeys == true },
            TypeText("ze"),
            Expect("typing “ze” chose zeta.txt", found: { $0.app.workspace?.storyTreeSelection ?? "none" }) {
                $0.app.workspace?.storyTreeSelection == "zeta.txt"
            },
            Click(.treeRow("deep/inner/x.txt"), count: 2),
            Expect.fileTabs("x.txt open") { tabs in tabs.contains { $0.path == "deep/inner/x.txt" && $0.active } },
            ExplorerShown(),
            Click(.treeRow("dest")),
            Command(.toggleExplorer),
            Command(.toggleExplorer),
            Expect("the active file revealed", found: { $0.app.workspace?.storyTreeSelection ?? "none" }) {
                $0.app.workspace?.storyTreeSelection == "deep/inner/x.txt"
            },
            Do("drop a file from outside on dest") { $0.app.workspace?.storyTreeDropFromOutside([Self.outside.path], into: "dest") },
            Expect("copied in, the original kept") { s in
                s.app.workspace?.storyHasFile("dest/" + Self.outside.lastPathComponent) == true
                    && FileManager.default.fileExists(atPath: Self.outside.path)
            },
            Do("clean up") { [confirms] _ in
                confirms.remove()
                try? FileManager.default.removeItem(at: Self.outside)
            },
        ]
    }
}

struct ExplorerShown: Step {
    var label: String { "Show the explorer if a file's tab closed it" }
    func run(_ story: StoryContext) async throws {
        guard story.app.workspace?.explorerOpen == false else { return }
        try await Command(.toggleExplorer).run(story)
        try await story.until("the explorer shown") { story.app.workspace?.explorerOpen == true }
    }
}

struct Holds: Step {
    let what: String
    let span: Duration
    let check: @MainActor (StoryContext) -> Bool
    var label: String { "Holds: \(what)" }
    init(_ what: String, for span: Duration = .milliseconds(400), _ check: @escaping @MainActor (StoryContext) -> Bool) {
        self.what = what
        self.span = span
        self.check = check
    }

    func run(_ story: StoryContext) async throws {
        let end = ContinuousClock.now + span
        repeat {
            guard check(story) else { throw StoryFailure.expectation(what) }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < end
    }
}

struct StaysPut: Step {
    let target: Locator
    let span: Duration
    var label: String { "\(target) stays put" }
    init(_ target: Locator, for span: Duration = .milliseconds(400)) {
        self.target = target
        self.span = span
    }

    func run(_ story: StoryContext) async throws {
        let element = try await story.element(target)
        guard let first = element.frame else { throw StoryFailure.expectation("\(target) on screen") }
        let end = ContinuousClock.now + span
        while ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(5))
            if let frame = element.frame, frame != first {
                throw StoryFailure.expectation("\(target) still (it moved from y \(Int(first.minY)) to \(Int(frame.minY)))")
            }
        }
    }
}

@MainActor private func rows(_ story: StoryContext) -> [String] { story.app.workspace?.storyTreeRows ?? [] }

final class ExplorerFolderClicks: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var files: [(path: String, text: String)] { [("docs/a.txt", "a\n"), ("docs/b.txt", "b\n"), ("z.txt", "z\n")] }

    override func steps() -> [any Step] {
        super.steps() + [
            Command(.toggleExplorer),
            WaitForElement(.treeRow("z.txt")),
            Click(.treeRow("docs"), count: 2),
            Expect("a double click opened and closed docs", found: { rows($0).joined(separator: ", ") }) { rows($0) == ["docs", "z.txt"] },
            Click(.treeRow("docs"), count: 3),
            Expect("a triple click left docs open", found: { rows($0).joined(separator: ", ") }) {
                rows($0) == ["docs", "docs/a.txt", "docs/b.txt", "z.txt"]
            },
            Click(.treeRow("docs")),
            Expect("one more click closed it", found: { rows($0).joined(separator: ", ") }) { rows($0) == ["docs", "z.txt"] },
        ]
    }
}

final class ExplorerDeselect: FilesStoryline {
    override class var tags: Set<Tag> { [.files, .gate] }
    override class var files: [(path: String, text: String)] { [("docs/a.txt", "a\n"), ("z.txt", "z\n")] }

    override func steps() -> [any Step] {
        super.steps() + [
            Command(.toggleExplorer),
            WaitForElement(.treeRow("docs")),
            Click(.treeRow("docs")),
            Expect("docs chosen and open", found: { $0.app.workspace?.storyTreeSelection ?? "none" }) {
                $0.app.workspace?.storyTreeSelection == "docs" && rows($0).contains("docs/a.txt")
            },
            Key(.escape),
            Expect("Esc chose nothing", found: { $0.app.workspace?.storyTreeSelection ?? "none" }) {
                $0.app.workspace?.storyTreeSelection == nil
            },
            Press(.id(StoryID.Explorer.newfile)),
            WaitForFocus(.id(StoryID.Explorer.namefield)),
            Expect("the name field sits in the folder itself", found: { rows($0).joined(separator: ", ") }) {
                rows($0).contains("\u{0}new") && !rows($0).contains("docs/\u{0}new")
            },
            Key(.escape),
            Expect("the field went", found: { rows($0).joined(separator: ", ") }) { !rows($0).contains { $0.hasSuffix("\u{0}new") } },
            Click(.treeRow("z.txt")),
            Press(.id(StoryID.Explorer.title)),
            Expect("the header's name chose nothing", found: { $0.app.workspace?.storyTreeSelection ?? "none" }) {
                $0.app.workspace?.storyTreeSelection == nil
            },
        ]
    }
}

final class ExplorerStickyFolders: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var needs: Needs { Needs(window: CGSize(width: 900, height: 480)) }
    override class var files: [(path: String, text: String)] {
        [("src/main.ts", "m\n")] + (0..<40).map { (String(format: "src/ui/f%02d.ts", $0), "f\n") }
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Command(.toggleExplorer),
            WaitForElement(.treeRow("src")),
            Click(.treeRow("src")),
            WaitForElement(.treeRow("src/ui")),
            Click(.treeRow("src/ui")),
            WaitForElement(.treeRow("src/ui/f05.ts")),
            Scroll(.treeRow("src/ui/f05.ts"), to: .by(330)),
            WaitForElement(.id(StoryID.Explorer.sticky("src/ui"))),
            WaitForElement(.id(StoryID.Explorer.sticky("src"))),
            Snapshot("explorer-sticky-folders"),
            Press(.id(StoryID.Explorer.sticky("src/ui"))),
            Expect("the pinned folder chosen", found: { $0.app.workspace?.storyTreeSelection ?? "none" }) {
                $0.app.workspace?.storyTreeSelection == "src/ui"
            },
            WaitForElement(.treeRow("src/ui")),
        ]
    }
}

final class ExplorerRenameAtOnce: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var files: [(path: String, text: String)] { [("b.txt", "b\n"), ("docs/a.txt", "a\n"), ("docs/c.txt", "c\n")] }

    override func steps() -> [any Step] {
        super.steps() + [
            Command(.toggleExplorer),
            WaitForElement(.treeRow("b.txt")),
            TreeMenuItem("b.txt", "Rename…"),
            WaitForFocus(.id(StoryID.Explorer.namefield)),
            Key(.cmd("a")),
            TypeText("renamed.txt"),
            Key(.returnKey),
            Holds("“renamed.txt” shows, “b.txt” never") { rows($0).contains("renamed.txt") && !rows($0).contains("b.txt") },
            Click(.treeRow("docs")),
            Expect("docs open") { rows($0).contains("docs/a.txt") },
            TreeMenuItem("docs", "Rename…"),
            WaitForFocus(.id(StoryID.Explorer.namefield)),
            Key(.cmd("a")),
            TypeText("notes"),
            Key(.returnKey),
            Holds("“notes” shows open with its files, “docs” never") {
                let shown = rows($0)
                return shown.contains("notes/a.txt") && shown.contains("notes/c.txt") && !shown.contains { $0.hasPrefix("docs") }
            },
        ]
    }
}

final class ExplorerSelectionStill: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var needs: Needs { Needs(window: CGSize(width: 900, height: 480)) }
    override class var files: [(path: String, text: String)] {
        (1...40).map { (String(format: "f%02d.txt", $0), "\($0)\n") }
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Command(.toggleExplorer),
            WaitForElement(.treeRow("f01.txt")),
            Click(.treeRow("f04.txt")),
            StaysPut(.treeRow("f04.txt")),
            Click(.treeRow("f01.txt")),
        ] + (0..<29).map { _ in Key(.down) as any Step } + [
            Expect("↓ chose f30.txt", found: { $0.app.workspace?.storyTreeSelection ?? "none" }) {
                $0.app.workspace?.storyTreeSelection == "f30.txt"
            },
            StaysPut(.treeRow("f30.txt")),
        ]
    }
}
