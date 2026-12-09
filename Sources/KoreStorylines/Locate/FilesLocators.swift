import KoreUI

extension Locator {
    static func treeRow(_ path: String) -> Locator {
        Locator(
            "the tree row “\(path)”",
            key: { app in
                guard let workspace = app.workspace else { return .failure(LocatorMiss("no workspace")) }
                guard workspace.explorerOpen else { return .failure(LocatorMiss("the tree row “\(path)”: the explorer is closed")) }
                guard workspace.storyHasFile(path) else { return .failure(LocatorMiss("the tree row “\(path)”: no such file in the folder")) }
                return .success(StoryID.Explorer.row(path))
            },
            reveal: { app in app.workspace?.storyRevealInTree(path) })
    }

    package static var editor: Locator {
        Locator("the editor") { app in
            guard let path = app.workspace?.storyActiveFile else { return .failure(LocatorMiss("the editor: the active tab isn't a file")) }
            return .success(StoryID.Editor.text(path))
        }
    }

    static func gutterChevron(line: Int) -> Locator {
        editorLine("the fold chevron on line \(line)", line) { workspace, index in
            if workspace.storyCanFold(line: index) { return .success(StoryID.Editor.gutterFold(index)) }
            return .failure(LocatorMiss("line \(line) doesn't fold", pending: !workspace.storyFoldsReady))
        }
    }

    package static func foldChip(line: Int) -> Locator {
        editorLine("the fold chip on line \(line)", line) { workspace, index in
            if workspace.storyIsFolded(line: index) { return .success(StoryID.Editor.foldChip(index)) }
            return .failure(LocatorMiss("line \(line) isn't folded"))
        }
    }

    private static func editorLine(
        _ description: String, _ line: Int, _ key: @escaping @MainActor (Workspace, Int) -> Result<StoryID, LocatorMiss>
    ) -> Locator {
        Locator(
            description,
            key: { app in
                guard let workspace = app.workspace, workspace.storyActiveFile != nil else {
                    return .failure(LocatorMiss("\(description): the active tab isn't a file"))
                }
                guard let count = workspace.storyLineCount else {
                    return .failure(LocatorMiss("\(description): the file isn't loaded as text", pending: true))
                }
                guard (1...max(count, 1)).contains(line) else { return .failure(LocatorMiss("\(description): the file has \(count) lines")) }
                return key(workspace, line - 1)
            },
            reveal: { app in app.workspace?.storyScrollEditor(toLine: line - 1) })
    }

    static func quickOpenRow(_ path: String) -> Locator {
        Locator("the quick open row “\(path)”") { app in
            guard let workspace = app.workspace else { return .failure(LocatorMiss("no workspace")) }
            guard workspace.storyQuickOpenShown else { return .failure(LocatorMiss("the quick open row “\(path)”: quick open is closed")) }
            return .success(StoryID.QuickOpen.row(path))
        }
    }

    static func searchFile(_ path: String) -> Locator {
        Locator("the search file row “\(path)”") { app in
            guard let workspace = app.workspace else { return .failure(LocatorMiss("no workspace")) }
            guard workspace.storySearchShown, let search = workspace.storySearch else {
                return .failure(LocatorMiss("the search file row “\(path)”: Search isn't showing"))
            }
            if search.hits.contains(where: { $0.path == path }) { return .success(StoryID.Search.file(path)) }
            return .failure(LocatorMiss("the search file row “\(path)”: no results in it", pending: !search.finished))
        }
    }

    static func searchResult(_ path: String, line: Int) -> Locator {
        let description = "the search result “\(path):\(line)”"
        return Locator(
            description,
            key: { app in
                guard let workspace = app.workspace else { return .failure(LocatorMiss("no workspace")) }
                guard workspace.storySearchShown, let search = workspace.storySearch else {
                    return .failure(LocatorMiss("\(description): Search isn't showing"))
                }
                if search.hits.contains(StorySearch.Hit(path: path, line: line)) { return .success(StoryID.Search.result(path, line: line - 1)) }
                let hits = search.hits.isEmpty ? "none" : search.hits.map(\.description).joined(separator: ", ")
                return .failure(LocatorMiss("\(description): the results are \(hits)", pending: !search.finished))
            },
            reveal: { app in app.workspace?.storyRevealSearchHit(path, line: line) })
    }
}
