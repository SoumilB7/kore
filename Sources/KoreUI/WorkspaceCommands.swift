import Foundation
import Observation

/// The folder window's menu commands, as actions on its workspace: the menu runs them for the
/// focused window, and storylines run the same ones for theirs (a window that isn't focused
/// has no focused value, so the menu can't reach it).
package enum WorkspaceCommand: String, CaseIterable, Sendable {
    case newTab, newBoard, closeTab, nextTab, previousTab, moveTabRight, moveTabLeft, save, saveAll, goToFile, goToLine, toggleExplorer, search
    case reloadTab, reload, stop, reopenClosedTab
}

extension Workspace {
    /// Whether the command does anything here (the menu item's enabled state).
    package func can(_ command: WorkspaceCommand) -> Bool {
        switch command {
        case .newTab, .closeTab, .nextTab, .previousTab, .moveTabRight, .moveTabLeft: true
        // In a box window only while the box lays it out: else it wouldn't be kept (`boxBoardLine`).
        case .newBoard: box == nil || boxLaysOut
        // A box's files aren't read from here yet, and its chats reload from the box.
        case .goToFile, .toggleExplorer, .search, .reloadTab, .reload: box == nil
        case .reopenClosedTab: canReopenClosedTab
        case .stop: activeTab.chat?.isBusy == true
        case .save, .goToLine: activeFile?.isText == true
        case .saveAll: hasUnsavedFiles
        }
    }

    package func perform(_ command: WorkspaceCommand) {
        guard can(command) else { return }
        switch command {
        case .reopenClosedTab: reopenClosedTab()
        case .newTab: newTab()
        case .newBoard: newBoard()
        case .closeTab: if selection.count > 1 { requestClose(selectedTabs) } else { requestClose(activeTab, window: isLast(activeTab)) }
        case .nextTab: selectAdjacent(1)
        case .previousTab: selectAdjacent(-1)
        case .moveTabRight: moveActive(by: 1)
        case .moveTabLeft: moveActive(by: -1)
        case .save: activeFile?.save()
        case .saveAll: saveAll()
        case .goToFile:
            // A file still opening must not take the caret from the field.
            activeFile?.editor.dropPendingFocus()
            quickOpen = .files
        case .goToLine:
            activeFile?.editor.dropPendingFocus()
            quickOpen = .line
        case .toggleExplorer:
            if explorerOpen, sidebar == .explorer {
                explorerOpen = false
            } else {
                explorerOpen = true
                sidebar = .explorer
            }
        case .search: showSearch()
        case .reloadTab: reload([activeTab])
        case .reload: reload()
        case .stop: activeTab.chat?.stop()
        }
    }

    /// The explorer is showing its file tree (the Hide Explorer state).
    var showsExplorer: Bool { explorerOpen && sidebar == .explorer }

    private func currentMenu() -> MenuState {
        MenuState(
            newBoard: can(.newBoard), local: box == nil, reopen: canReopenClosedTab, stop: can(.stop), textFile: can(.save),
            saveAll: can(.saveAll), showsExplorer: showsExplorer, terminalOpen: terminals.isOpen, terminalActive: terminals.active != nil)
    }

    /// Keeps `menu` as the window is, written only when it changes.
    func watchMenu() {
        let now = withObservationTracking { currentMenu() } onChange: { [weak self] in
            Task { @MainActor in self?.watchMenu() }
        }
        if menu != now { menu = now }
    }
}

/// What the menu bar's items for a window show, apart from the window: a tab switch that changes
/// none of it rebuilds no menu.
struct MenuState: Equatable {
    var newBoard = false
    /// A folder on this Mac (not a box's): its files, search and reload.
    var local = false
    var reopen = false
    var stop = false
    /// The active tab is a text file: Save and Go to Line.
    var textFile = false
    var saveAll = false
    var showsExplorer = false
    var terminalOpen = false
    var terminalActive = false
}
