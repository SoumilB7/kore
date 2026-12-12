import AppKit
import KoreUI

package struct Command: Step {
    let command: WorkspaceCommand
    package var label: String {
        switch command {
        case .newTab: "New tab"
        case .newBoard: "New board"
        case .closeTab: "Close the tab"
        case .reopenClosedTab: "Reopen the closed tab"
        case .nextTab: "Show the next tab"
        case .previousTab: "Show the previous tab"
        case .moveTabRight: "Move the tab right"
        case .moveTabLeft: "Move the tab left"
        case .save: "Save the file"
        case .saveAll: "Save all files"
        case .goToFile: "Go to file"
        case .goToLine: "Go to line"
        case .toggleExplorer: "Show or hide the explorer"
        case .search: "Search the folder"
        case .reloadTab: "Reload the tab"
        case .reload: "Reload the window"
        case .stop: "Stop the chat"
        }
    }
    package init(_ command: WorkspaceCommand) { self.command = command }

    package func run(_ story: StoryContext) async throws {
        guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the folder's workspace") }
        guard workspace.can(command) else { throw StoryFailure.expectation("“\(label)” to be available (its menu item is disabled)") }
        workspace.perform(command)
        try await story.idle()
    }
}

struct WindowCommand: Step {
    package enum Item: Sendable { case closeWindow }
    let item: Item
    package var label: String {
        switch item {
        case .closeWindow: "Close the window"
        }
    }
    package init(_ item: Item) { self.item = item }

    package func run(_ story: StoryContext) async throws {
        guard let window = story.window else { throw StoryFailure.modelMissing("the folder's window") }
        switch item {
        case .closeWindow: window.performClose(nil)
        }
        try await story.idle()
    }
}
