import AppKit
import Foundation
import KoreUI

@MainActor
enum NarrowTabs {
    static let size = CGSize(width: 560, height: 700)
    static let menu = ["Rename…", "Copy Chat", "Cut Chat", "Add to New Group", "Close Tab"]

    static func row(_ id: String) -> Locator {
        Locator("the chat \(id)'s row in the hidden tabs") { app in
            guard let tab = app.workspace?.tabs.first(where: { $0.chat?.sessionId == id }) else { return .failure(LocatorMiss("no tab has the chat \(id)")) }
            return .success(StoryID.Titlebar.hiddenTab(tab.id))
        }
    }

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

private struct ShowHiddenTabs: Step {
    var label: String { "Show the hidden tabs" }

    func run(_ story: StoryContext) async throws {
        if StoryElement(StoryID.Titlebar.hiddenTabs) == nil { try await Press(.id(StoryID.Titlebar.overflow)).run(story) }
        try await WaitForElement(.id(StoryID.Titlebar.hiddenTabs)).run(story)
    }
}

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
