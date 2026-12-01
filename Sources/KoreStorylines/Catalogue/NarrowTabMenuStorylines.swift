import AppKit
import Foundation
import KoreUI

// A small window (owner, 0.3.10: "right-clicking a chat does nothing" there, so Copy Chat
// couldn't be reached): at 560 pt the active chat shows as its name before the strip and the
// tabs out of view are rows in `»N`'s list. A right-click on either has the tab's own menu, and
// its actions do what they do on a tab. Copies go to the run's own folders.

@MainActor
enum NarrowTabs {
    static let size = CGSize(width: 560, height: 700)
    /// What a chat's menu has, wherever it's opened.
    static let menu = ["Rename…", "Copy Chat", "Cut Chat", "Add to New Group", "Close Tab"]

    /// The row of the chat with session `id` in `»N`'s list.
    static func row(_ id: String) -> Locator {
        Locator("the chat \(id)'s row in the hidden tabs") { app in
            guard let tab = app.workspace?.tabs.first(where: { $0.chat?.sessionId == id }) else { return .failure(LocatorMiss("no tab has the chat \(id)")) }
            return .success(StoryID.Titlebar.hiddenTab(tab.id))
        }
    }

    /// The menu open now has each of `titles`.
    static func menuHas(_ titles: [String]) -> [any Step] {
        [
            WaitForElement(.id(StoryID.Options.panel)),
            Expect("the menu has \(titles.joined(separator: " · "))", found: { _ in StoryMenus.open.filter { !$0.isEmpty }.joined(separator: " · ") }) { _ in
                titles.allSatisfy(StoryMenus.open.contains)
            },
        ]
    }

    static func held(_ session: String) -> Expect {
        Expect("the chat held, as a copy", found: { _ in ChatPasteStory.held.map { "\($0.id) cut \($0.cut)" } }) { _ in
            ChatPasteStory.held?.id == session && ChatPasteStory.held?.cut == false
        }
    }
}

/// `»N`'s list open, if it isn't.
private struct ShowHiddenTabs: Step {
    var label: String { "Show the hidden tabs" }

    func run(_ story: StoryContext) async throws {
        if StoryElement(StoryID.Titlebar.hiddenTabs) == nil { try await Press(.id(StoryID.Titlebar.overflow)).run(story) }
        try await WaitForElement(.id(StoryID.Titlebar.hiddenTabs)).run(story)
    }
}

/// The active chat's name before a narrow strip: the tab's menu on a right-click. Copy Chat holds
/// the chat; Rename… asks for its new name and renames it.
final class NarrowChatNameMenu: OpenEndStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var needs: Needs { Needs(window: NarrowTabs.size) }

    override func steps() -> [any Step] {
        let session = session
        let source: @MainActor (StoryContext) throws -> ChatTab = { story in try TabPaste.tab(story, session: session) }
        return opened() + [
            TabPaste.scratch(session, provider: variant.provider),
            OpenTabs(4),
            Do("The chat's tab in front") { story in
                let workspace = try TabPaste.workspace(story)
                let tab = try source(story)
                workspace.storySelect(tabAt: workspace.tabs.firstIndex { $0 === tab } ?? 0)
            },
            WaitIdle(),
            ExpectElement(.id(StoryID.Titlebar.tabName)),
            RightClick(.id(StoryID.Titlebar.tabName)),
        ] + NarrowTabs.menuHas(NarrowTabs.menu) + [
            Snapshot("narrow-name-menu"),
            PickOption("Copy Chat"),
            NarrowTabs.held(session),
            RightClick(.id(StoryID.Titlebar.tabName)), PickOption("Rename…"),
            WaitForElement(.id(StoryID.Ask.card)),
            Expect("the question is “rename-chat”") { _ in KoreAsk.storyOpen == "rename-chat" },
            Key(.cmd("a")), TypeText("Narrow name"), Key(.returnKey),
            ExpectElement(.id(StoryID.Ask.card), .absent),
            Expect("renamed", found: { story in try? source(story).title }) { story in try source(story).title == "Narrow name" },
            TabPaste.reset(),
        ]
    }
}

/// A chat out of view in `»N`'s list: its row has the tab's menu. Copy Chat holds it, Add to New
/// Group groups it, Close Tab closes it.
final class NarrowHiddenTabMenu: OpenEndStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var needs: Needs { Needs(window: NarrowTabs.size) }

    override func steps() -> [any Step] {
        let session = session
        let row = NarrowTabs.row(session)
        let source: @MainActor (StoryContext) throws -> ChatTab = { story in try TabPaste.tab(story, session: session) }
        return opened() + [
            TabPaste.scratch(session, provider: variant.provider),
            OpenTabs(8),
            ShowHiddenTabs(),
            WaitForElement(row),
            RightClick(row),
        ] + NarrowTabs.menuHas(NarrowTabs.menu) + [
            Snapshot("narrow-hidden-menu"),
            PickOption("Copy Chat"),
            NarrowTabs.held(session),
            ShowHiddenTabs(), RightClick(row), PickOption("Add to New Group"),
            Expect("the chat's tab in a group") { story in
                let workspace = try TabPaste.workspace(story)
                return workspace.tabGroups.member[try source(story).id] != nil
            },
            Key(.escape),
            Expect("the group's popup closed") { story in try TabPaste.workspace(story).groupEdit == nil },
            ShowHiddenTabs(), RightClick(row), PickOption("Close Tab"),
            Expect("the chat's tab closed") { story in try TabPaste.workspace(story).tabs.allSatisfy { $0.chat?.sessionId != session } },
            TabPaste.reset(),
        ]
    }
}
