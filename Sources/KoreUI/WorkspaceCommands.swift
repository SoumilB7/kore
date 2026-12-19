import Foundation
import Observation

package enum WorkspaceCommand: String, CaseIterable, Sendable {
    case newTab, newBoard, closeTab, nextTab, previousTab, moveTabRight, moveTabLeft, save, saveAll, goToFile, goToLine, toggleExplorer, search
    case reloadTab, reload, stop, reopenClosedTab
}

extension Workspace {
    package func can(_ command: WorkspaceCommand) -> Bool {
        switch command {
        case .newTab, .closeTab, .nextTab, .previousTab, .moveTabRight, .moveTabLeft: true
        case .newBoard: box == nil || boxLaysOut
        case .goToFile, .toggleExplorer, .search, .reloadTab, .reload: box == nil
        case .reopenClosedTab: canReopenClosedTab
        case .stop: activeTab.chat?.isBusy == true
        case .save, .goToLine: activeFile?.isText == true
        case .saveAll: hasUnsavedFiles
        }
    }

    func hint(_ title: String, _ key: String, _ command: WorkspaceCommand) -> String { can(command) ? "\(title) (\(key))" : title }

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

    var showsExplorer: Bool { explorerOpen && sidebar == .explorer }

    private func currentMenu() -> MenuState {
        MenuState(
            newBoard: can(.newBoard), local: box == nil, reopen: canReopenClosedTab, stop: can(.stop), textFile: can(.save),
            saveAll: can(.saveAll), showsExplorer: showsExplorer, terminalOpen: terminals.isOpen, terminalActive: terminals.active != nil)
    }

    func watchMenu() {
        let now = withObservationTracking { currentMenu() } onChange: { [weak self] in
            Task { @MainActor in self?.watchMenu() }
        }
        if menu != now { menu = now }
    }
}

struct MenuState: Equatable {
    var newBoard = false
    var local = false
    var reopen = false
    var stop = false
    var textFile = false
    var saveAll = false
    var showsExplorer = false
    var terminalOpen = false
    var terminalActive = false
}
