import AppKit
import Foundation
import KoreUI
import src

final class CloseGoesBackToThePreviousTab: ChatStoryline {
    static let file = "notes.md"
    override class var tags: Set<Tag> { [.chat, .files, .gate] }
    override class var script: CLIScript {
        CLIScript(turns: [[.startTurn, .fileEdit(path: file, content: "# Notes\n\nWritten by the script.\n"), .finishTurn(.completed)]])
    }

    private final class Kept {
        var tabs: [String: UUID] = [:]
        var neighbour: UUID?
    }

    private static func kept(_ story: StoryContext) -> Kept { story.stash(Kept.self) { Kept() } }

    private static func workspace(_ story: StoryContext) throws -> Workspace {
        guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the workspace") }
        return workspace
    }

    private static func id(_ story: StoryContext, _ name: String) throws -> UUID {
        guard let id = kept(story).tabs[name] else { throw StoryFailure.modelMissing("tab \(name)") }
        return id
    }

    private static func note(_ name: String) -> Do {
        Do("the selected tab is \(name)") { story in kept(story).tabs[name] = try workspace(story).activeTab.id }
    }

    @MainActor private static var located: [String: UUID] = [:]

    private static func tab(_ name: String) -> Locator {
        Locator("tab \(name)") { _ in
            guard let id = located[name] else { return .failure(LocatorMiss("tab \(name) not noted")) }
            return .success(StoryID.Tabs.tab(id))
        }
    }

    private static func pick(_ name: String) -> [any Step] {
        [
            Do("tab \(name) found by its id") { story in located[name] = try id(story, name) },
            Press(tab(name)),
            selected(name),
        ]
    }

    private static func selected(_ name: String) -> Expect {
        Expect("tab \(name) selected", found: { story in (try? workspace(story).activeTab.id).map { "\($0)" } }) { story in
            try workspace(story).activeTab.id == id(story, name)
        }
    }

    private static var noteNeighbour: Do {
        Do("its neighbour noted") { story in
            let w = try workspace(story)
            guard let index = w.tabs.firstIndex(where: { $0.id == w.activeTab.id }) else { throw StoryFailure.modelMissing("the selected tab") }
            let left = w.tabs.filter { $0.id != w.activeTab.id }
            kept(story).neighbour = left.isEmpty ? nil : left[min(index, left.count - 1)].id
        }
    }

    private static func notNeighbour(_ name: String) -> Expect {
        Expect("\(name) isn't the closing tab's neighbour") { story in kept(story).neighbour != (try id(story, name)) }
    }

    private static var openFile: [any Step] {
        [
            WaitForElement(.id(StoryID.Transcript.fileName(file))),
            Press(.id(StoryID.Transcript.fileName(file))),
            Expect.fileTabs("the file in its tab, selected") { $0.contains { $0.path == file && $0.active } },
            note("F"),
        ]
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("Write the notes"), TurnFinished(1), WaitIdle(),
            Self.note("A"),
            OpenTabs(3),
            Do("the other chats noted") { story in
                let w = try Self.workspace(story)
                let others = w.tabs.filter { $0.id != (try? Self.id(story, "A")) && $0.chat != nil }
                guard others.count == 3 else { throw StoryFailure.modelMissing("three more chats") }
                for (name, tab) in zip(["B", "C", "E"], others) { Self.kept(story).tabs[name] = tab.id }
            },
        ] + Self.pick("A") + Self.openFile + [
            Self.noteNeighbour, Self.notNeighbour("A"),
            Command(.closeTab),
            Expect.fileTabs("the file closed") { !$0.contains { $0.path == Self.file } },
            Self.selected("A"),
            Snapshot("back-to-chat"),
        ] + Self.openFile + [
            Do("A closed by its tab's ×") { story in
                guard let press = StoryElement(StoryID.Tabs.tab(try Self.id(story, "A")).part(.close))?.press else { throw StoryFailure.modelMissing("tab A's ×") }
                press()
            },
            Until("tab A gone", timeout: .seconds(5)) { story in try !Self.workspace(story).tabs.contains { $0.id == (try Self.id(story, "A")) } },
            Self.selected("F"),
            Self.noteNeighbour,
            Command(.closeTab),
            Expect("the file's neighbour selected", found: { story in (try? Self.workspace(story).activeTab.id).map { "\($0)" } }) { story in
                let w = try Self.workspace(story)
                return Self.kept(story).neighbour != nil && w.activeTab.id == Self.kept(story).neighbour
            },
        ] + Self.pick("E") + Self.pick("B") + [
            OpenTabs(1), Self.note("D"),
            Self.noteNeighbour, Self.notNeighbour("B"),
            Command(.closeTab),
            Self.selected("B"),
            Self.noteNeighbour, Self.notNeighbour("E"),
            Command(.closeTab),
            Self.selected("E"),
        ]
    }
}
