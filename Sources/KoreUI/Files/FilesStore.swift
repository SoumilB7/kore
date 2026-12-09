import AppKit
import HostClient
import KoreCore
import Observation

/// The folder's files as the explorer shows them: folders listed when first opened, a chain
/// of single-folder folders shown as one row, git states, and one FSEvents stream for the
/// window that keeps listings, git states and open files current while agents edit.
/// Made when the explorer first opens or a file tab first shows, not with the window.
@MainActor @Observable
final class FilesStore {
    struct Node: Equatable, Sendable {
        let path: String
        let name: String
        let isFolder: Bool
    }

    /// A visible row: one file or folder, or a chain of folders that each hold one folder.
    struct Row: Identifiable, Equatable {
        enum Kind: Equatable { case node, newFile, newFolder }

        /// The path the row acts on (the chain's last folder).
        let id: String
        /// The chain's names, root-most first; one name for most rows.
        let names: [String]
        let depth: Int
        let isFolder: Bool
        let isOpen: Bool
        var kind = Kind.node

        /// The folder each name stands for, root-most first; the last is `id`.
        var paths: [String] {
            var paths = [id]
            for _ in names.dropLast() { paths.insert((paths[0] as NSString).deletingLastPathComponent, at: 0) }
            return paths
        }

        /// The row is `path`, or a chain with `path` as one of its folders.
        func shows(_ path: String) -> Bool { id == path || (names.count > 1 && paths.contains(path)) }

        /// The chain's folder `offset` names on from `path` (← and → step through them), if there's one.
        func path(_ offset: Int, from path: String) -> String? {
            guard names.count > 1 else { return nil }
            let paths = self.paths
            guard let i = paths.firstIndex(of: path), paths.indices.contains(i + offset) else { return nil }
            return paths[i + offset]
        }
    }

    enum Edit: Equatable {
        case newFile(parent: String)
        case newFolder(parent: String)
        case rename(String)
    }

    let root: String
    private(set) var rows: [Row] = []
    /// Each path a row shows (a chain's every folder) to that row's place in `rows`.
    @ObservationIgnored private var places: [String: Int] = [:]
    private(set) var git = GitStatus.empty
    private(set) var rootLoaded = false
    private(set) var rootError = false
    /// Any rows to show; the explorer's frame reads this, not `rows`, so a folder opening
    /// redraws only the list.
    private(set) var hasRows = false
    /// The row the keys are on (VS Code's focus). With one item chosen, also the choice.
    var selection: String? {
        didSet {
            // Moved off the chosen rows (a plain click, an arrow, a rename): back to one.
            if !picked.isEmpty, selection.map(picked.contains) != true { picked = [] }
        }
    }
    /// The rows chosen with ⌘ or ⇧ (VS Code's multi-select), the selection among them; empty
    /// while one row is chosen.
    private(set) var picked: Set<String> = []
    /// Storylines: the tree has the keys (type to find, ⌘A).
    @ObservationIgnored var storyHasKeys = false
    /// Where a ⇧ range starts: the last row clicked without ⇧.
    @ObservationIgnored private(set) var anchor: String?
    /// The row a click chose: it's in view, so the list doesn't scroll to it (the keys' and a
    /// reveal's selection does).
    @ObservationIgnored var pointed: String?
    /// Counts reveals and clicks: a reveal still listing its folders when a later one or a click
    /// comes doesn't take the selection back.
    @ObservationIgnored private var choices = 0
    /// ⌘C / ⌘X in the tree: the paths and whether ⌘V moves them.
    @ObservationIgnored var clipboard: (paths: [String], cut: Bool)?
    /// The window's undo manager, from the explorer that shows this tree (for storylines' ⌘Z).
    @ObservationIgnored weak var undo: UndoManager?
    /// The folder a drag is over: it and its open rows fill (look §3).
    var dropTarget: String? { dropping.target }
    /// A drag over the tree: its target, badge and the folders it sprang open.
    @ObservationIgnored let dropping = TreeDropping()
    var edit: Edit? {
        didSet { if edit != oldValue { rebuild() } }
    }
    /// Tells the workspace which paths changed on disk (for its open files).
    @ObservationIgnored var onChange: (([String]) -> Void)?
    /// Tells the workspace which work trees (this folder's or one nested in it) moved `HEAD`,
    /// the index or a branch: commit, checkout, reset, stash, pull. Their open files' change
    /// bars are against a `HEAD` that's gone.
    @ObservationIgnored var onGitMove: (([String]) -> Void)?
    /// The root itself was renamed, moved or deleted, or can't be listed: the window checks
    /// where its folder went.
    @ObservationIgnored var onRootMoved: (() -> Void)?

    /// A folder listed or dropped tells the watcher's scope; a listing read again doesn't.
    @ObservationIgnored private var children: [String: [Node]] = [:] {
        didSet { if children.count != scopeCount { noteScope() } }
    }
    @ObservationIgnored private var scopeCount = 0
    /// What the watcher's queue keeps for main (`worth`): the listed folders, the open files.
    @ObservationIgnored private let scope = WatchScope()
    @ObservationIgnored private var expanded: Set<String> = []
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var gitRefresh: Task<Void, Never>?
    /// Git is running for `gitRefresh`; a change meanwhile sets `gitAgain` for one more read.
    @ObservationIgnored private var gitReading = false
    @ObservationIgnored private var gitAgain = false
    @ObservationIgnored private var moved: Set<String> = []
    @ObservationIgnored private var movedReport: Task<Void, Never>?
    /// Folders to list again, and the pass listing them: reloads asked for meanwhile join it,
    /// and the rows are rebuilt once at its end.
    @ObservationIgnored private var reloadQueue: Set<String> = []
    /// Folders whose listing `place` or `unplace` changed since it was last read from disk.
    @ObservationIgnored private var placed: Set<String> = []
    @ObservationIgnored private var reloading: Task<Void, Never>?
    /// The last paste, duplicate or drop: the next waits for it, so its " copy" names see the
    /// files the one before made.
    @ObservationIgnored private var fileWork: Task<Void, Never>?
    /// Pastes, duplicates and drops running or waiting.
    @ObservationIgnored private(set) var fileWorks = 0

    /// `.git` and Finder's litter are hidden; other dotfiles show (VS Code's `files.exclude`).
    nonisolated private static let hidden: Set<String> = [".git", ".DS_Store", ".svn", ".hg"]

    init(folder: URL) {
        root = realPath(folder.path)
        dropping.isOpen = { [weak self] in self?.isExpanded($0) ?? true }
        dropping.expand = { [weak self] in self?.expand($0) }
        dropping.collapse = { [weak self] in self?.collapse($0) }
        let scope = scope
        watcher = FolderWatcher(URL(fileURLWithPath: root), filter: { [root] in Self.worth($0, root: root, scope: scope.now) }) { [weak self] paths in
            self?.changed(paths)
        }
        watcher?.rootChanged = { [weak self] in self?.onRootMoved?() }
        Task { await load(root) }
        refreshGit()
    }

    func stop() {
        watcher?.stop()
        watcher = nil
    }

    private func noteScope() {
        scopeCount = children.count
        scope.folders = Set(children.keys)
    }

    /// The files open in this window's tabs: a change to one always reaches it, wherever it is.
    func watch(open files: Set<String>) {
        scope.files = files
    }

    /// Folders a package manager or a build fills with thousands of files: what changes in them
    /// reaches main only when it's shown (the folder listed in the Explorer) or open.
    nonisolated static let churned: Set<String> = ["node_modules", ".build", "target", "dist", "build", ".next", "DerivedData"]

    /// Paths `changed` needs, sorted on the watcher's queue: git's index, `HEAD` and refs (no
    /// other `.git` churn), whatever is in an open file or a listed folder, and anything else
    /// outside the churned folders (it may change what git says). Each path once.
    nonisolated static func worth(_ paths: [String], root: String, scope: (folders: Set<String>, files: Set<String>)) -> [String] {
        var seen: Set<String> = []
        var kept: [String] = []
        for path in paths where seen.insert(path).inserted {
            if path.range(of: "/.git/") != nil || path.hasSuffix("/.git") {
                if path.hasSuffix("/index") || path.hasSuffix("/HEAD") || path.contains("/refs/") { kept.append(path) }
                continue
            }
            let shown = scope.files.contains(path) || scope.folders.contains(path)
                || scope.folders.contains((path as NSString).deletingLastPathComponent)
            if !shown, inChurned(path, root: root) { continue }
            kept.append(path)
        }
        return kept
    }

    /// Whether a folder on `path` below `root` (the last name too) is one of `churned`; the
    /// root's own place (a project under ~/build) never counts.
    nonisolated static func inChurned(_ path: String, root: String) -> Bool {
        let below = path.hasPrefix(root + "/") ? path.dropFirst(root.count + 1) : Substring(path)
        return below.split(separator: "/").contains { churned.contains(String($0)) }
    }

    func isExpanded(_ path: String) -> Bool { expanded.contains(path) }

    func state(of path: String) -> GitStatus.State? { git.state(of: path) }

    func relative(_ path: String) -> String {
        path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
    }

    // MARK: - Opening folders

    func toggle(_ path: String) {
        if expanded.contains(path) { collapse(path) } else { expand(path) }
    }

    func expand(_ path: String) {
        expanded.insert(path)
        // The chevron turns at once; a folder not listed yet fills in when its listing comes.
        rebuild()
        if children[path] == nil { Task { await load(path) } }
    }

    func collapse(_ path: String) {
        expanded.remove(path)
        rebuild()
    }

    func collapseAll() {
        expanded.removeAll()
        rebuild()
    }

    /// The tree shows `path` selected already (the file a click in it opened).
    func shows(_ path: String) -> Bool { selection == path && row(showing: path)?.id == path }

    /// Opens the folders down to `path` and selects it (a file opened elsewhere, the path row).
    func reveal(_ path: String) async {
        guard !shows(path) else { return }
        choices += 1
        let choice = choices
        var folder = (path as NSString).deletingLastPathComponent
        var chain: [String] = []
        while folder.count > root.count, folder.hasPrefix(root) {
            chain.insert(folder, at: 0)
            folder = (folder as NSString).deletingLastPathComponent
        }
        for folder in chain {
            expanded.insert(folder)
            if children[folder] == nil { await load(folder, rebuilding: false) }
        }
        if choice == choices, selection != path { selection = path }
        rebuild()
    }

    func refresh() {
        reload(Set(children.keys))
        refreshGit()
    }

    /// Lists a folder off the main thread. A folder holding just one folder lists that one too,
    /// so the chain shows as one row.
    private func load(_ folder: String, rebuilding: Bool = true) async {
        var listed: [Node]?
        repeat {
            placed.remove(folder)
            listed = await Task.detached { Self.list(folder) }.value
            // Changed here meanwhile (a restore, a rename): this listing is older than that; again.
        } while placed.contains(folder)
        if folder == root {
            rootLoaded = true
            rootError = listed == nil
            if listed == nil { onRootMoved?() }
        }
        guard let listed else {
            children[folder] = nil
            if rebuilding { rebuild() }
            return
        }
        children[folder] = listed
        if expanded.contains(folder), listed.count == 1, let only = listed.first, only.isFolder, children[only.path] == nil {
            expanded.insert(only.path)
            await load(only.path, rebuilding: false)
        }
        if rebuilding { rebuild() }
    }

    /// A folder's entries, folders first (the path row's menu lists them too).
    nonisolated static func list(_ folder: String) -> [Node]? {
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys) else {
            return nil
        }
        return urls.compactMap { url -> Node? in
            let name = url.lastPathComponent
            guard !hidden.contains(name), !FileCarry.isStaging(name) else { return nil }
            let values = try? url.resourceValues(forKeys: Set(keys))
            // Packages (.app, .xcodeproj) are folders here, as in VS Code.
            return Node(path: folder + "/" + name, name: name, isFolder: values?.isDirectory == true)
        }
        .sorted(by: ordered)
    }

    /// The tree's order: folders first, then by name as Finder sorts.
    nonisolated private static func ordered(_ a: Node, _ b: Node) -> Bool {
        a.isFolder != b.isFolder ? a.isFolder : a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    /// Lists `folders` again (those shown or listed before) and rebuilds the rows once.
    private func reload(_ folders: Set<String>) {
        reloadQueue.formUnion(folders)
        guard reloading == nil else { return }
        reloading = Task {
            while !reloadQueue.isEmpty {
                let folders = reloadQueue
                reloadQueue = []
                for folder in folders where folder == root || children[folder] != nil || expanded.contains(folder) {
                    await load(folder, rebuilding: false)
                }
            }
            reloading = nil
            rebuild()
        }
    }

    // MARK: - Listings changed in place

    /// What we just made, renamed, moved or trashed shows at once: the listings we hold change
    /// here, and the folder's listing from disk follows. Only folders listed already change.
    private func place(_ path: String, isFolder: Bool) {
        let folder = parent(of: path)
        guard var list = children[folder], !list.contains(where: { $0.path == path }) else { return }
        list.append(Node(path: path, name: (path as NSString).lastPathComponent, isFolder: isFolder))
        children[folder] = list.sorted(by: Self.ordered)
        placed.insert(folder)
    }

    private func unplace(_ path: String) {
        let folder = parent(of: path)
        guard children[folder]?.contains(where: { $0.path == path }) == true else { return }
        children[folder]?.removeAll { $0.path == path }
        placed.insert(folder)
    }

    /// Whether `path` is a folder: its listed row's kind, else the disk's.
    private func isFolder(_ path: String) -> Bool {
        if let node = children[parent(of: path)]?.first(where: { $0.path == path }) { return node.isFolder }
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &folder) && folder.boolValue
    }

    // MARK: - Rows

    private func rebuild() {
        var rows: [Row] = []
        append(children: root, depth: 0, into: &rows)
        if self.rows != rows {
            self.rows = rows
            places = Self.places(rows)
        }
        if hasRows == rows.isEmpty { hasRows = !rows.isEmpty }
    }

    private func append(children folder: String, depth: Int, into rows: inout [Row]) {
        switch edit {
        case .newFolder(let parent) where parent == folder:
            rows.append(Row(id: folder + "/\u{0}new", names: [""], depth: depth, isFolder: true, isOpen: false, kind: .newFolder))
        case .newFile(let parent) where parent == folder:
            rows.append(Row(id: folder + "/\u{0}new", names: [""], depth: depth, isFolder: false, isOpen: false, kind: .newFile))
        default:
            break
        }
        for node in withPending(children[folder], in: folder) {
            guard node.isFolder else {
                rows.append(Row(id: node.path, names: [node.name], depth: depth, isFolder: false, isOpen: false))
                continue
            }
            // Compact a chain of folders that each hold only one folder (not while renaming in it).
            var names = [node.name]
            var path = node.path
            while expanded.contains(path), let inner = children[path], inner.count == 1, let only = inner.first, only.isFolder,
                edit != .rename(path), edit != .rename(only.path), edit != .newFile(parent: path), edit != .newFolder(parent: path)
            {
                names.append(only.name)
                path = only.path
            }
            let open = expanded.contains(path)
            rows.append(Row(id: path, names: names, depth: depth, isFolder: true, isOpen: open))
            if open { append(children: path, depth: depth + 1, into: &rows) }
        }
    }

    /// A folder's entries and those on their way into it (`FileCarries`), in the tree's order.
    private func withPending(_ listed: [Node]?, in folder: String) -> [Node] {
        guard let listed else { return [] }
        let coming = FileCarries.shared.pending(in: .mac(folder))
        guard !coming.isEmpty else { return listed }
        let names = Set(listed.map(\.name))
        let extra = coming.filter { !names.contains($0.name) }.map { Node(path: folder + "/" + $0.name, name: $0.name, isFolder: $0.isFolder) }
        return (listed + extra).sorted(by: Self.ordered)
    }

    /// Entries on their way came or went.
    func carriesChanged() { rebuild() }

    /// A carry landed these here: their folders listed again, the last one chosen.
    func landed(_ paths: [String]) async {
        for folder in Set(paths.map(parent(of:))) where folder == root || children[folder] != nil {
            await load(folder, rebuilding: false)
        }
        if let last = paths.last {
            if parent(of: last) != root { expanded.insert(parent(of: last)) }
            selection = last
        }
        rebuild()
    }

    /// The parent folder rows show their guide brighter for (the selection's folder).
    func parent(of path: String) -> String { (path as NSString).deletingLastPathComponent }

    /// The row showing `path`: its own, or the chain it's a folder of.
    func row(showing path: String) -> Row? { index(showing: path).map { rows[$0] } }

    /// Where that row is in `rows`.
    func index(showing path: String) -> Int? { places[path] }

    static func places(_ rows: [Row]) -> [String: Int] {
        var places: [String: Int] = [:]
        places.reserveCapacity(rows.count)
        for (i, row) in rows.enumerated() {
            for path in row.names.count > 1 ? row.paths : [row.id] where places[path] == nil { places[path] = i }
        }
        return places
    }

    /// The folder whose name is underlined: a chain's selected folder (its last when the row
    /// is picked as a whole), or the folder a new item's field goes in when that field split it
    /// from its chain or sits under it.
    var markedFolder: String? {
        switch edit {
        case .newFile(let parent), .newFolder(let parent):
            guard parent != root else { return nil }
            if let inner = children[parent], inner.count == 1, inner[0].isFolder { return parent }
            return (row(showing: parent)?.names.count ?? 0) > 1 ? parent : nil
        case .rename: return nil
        case nil:
            guard let selection, let row = row(showing: selection), row.names.count > 1 else { return nil }
            return selection
        }
    }

    // MARK: - Changes on disk

    private func changed(_ paths: [String]) {
        var folders: Set<String> = []
        var gitChanged = false
        var files: [String] = []
        var trees: Set<String> = []
        for path in paths {
            if let git = path.range(of: "/.git/") ?? path.range(of: "/.git", options: [.anchored, .backwards]) {
                // Commits, staging, checkouts; not object churn.
                if path.hasSuffix("/index") || path.hasSuffix("/HEAD") || path.contains("/refs/") {
                    gitChanged = true
                    trees.insert(String(path[..<git.lowerBound]))
                }
                continue
            }
            // Under an ignored folder (a build, node_modules, a venv) nothing git reports can
            // change, and builds and tests write thousands of files there: those don't ask git
            // again. `.gitignore` itself is never under one.
            if !gitChanged, git.state(of: path) != .ignored { gitChanged = true }
            files.append(path)
            let parent = (path as NSString).deletingLastPathComponent
            if children[parent] != nil { folders.insert(parent) }
            if children[path] != nil { folders.insert(path) }
        }
        if !folders.isEmpty { reload(folders) }
        if gitChanged { refreshGit() }
        if !trees.isEmpty { report(moved: trees) }
        if !files.isEmpty { onChange?(files) }
    }

    /// A commit writes the index, a ref and `HEAD` over a few events: one report once they stop.
    private func report(moved trees: Set<String>) {
        moved.formUnion(trees)
        movedReport?.cancel()
        movedReport = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if Task.isCancelled { return }
            let trees = Array(moved)
            moved = []
            movedReport = nil
            onGitMove?(trees)
        }
    }

    /// Git states, at most every half second while files keep changing. A change that comes in
    /// while git runs gets one more read after it, so the last change is never missed.
    private func refreshGit() {
        guard gitRefresh == nil else {
            // Before git starts, the coming read takes this change in already.
            if gitReading { gitAgain = true }
            return
        }
        let root = URL(fileURLWithPath: root)
        gitAgain = false
        gitRefresh = Task {
            try? await Task.sleep(for: .milliseconds(500))
            gitReading = true
            let status = await GitStatus.read(root) ?? .empty
            gitReading = false
            if status != git { git = status }
            gitRefresh = nil
            if gitAgain { refreshGit() }
        }
    }

    // MARK: - File operations

    enum Failure: Error, Equatable {
        case exists(String)
        case invalid
        case system(String)

        var message: String {
            switch self {
            case .exists(let name): "A file or folder named \(name) already exists here."
            case .invalid: "A name can't contain “/” or be empty."
            case .system(let reason): reason
            }
        }
    }

    /// Whether `name` would clash in `folder` (for the inline field's outline).
    func clash(_ name: String, in folder: String, except: String? = nil) -> Failure? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.contains("/") { return .invalid }
        let path = folder + "/" + trimmed
        if path != except, FileManager.default.fileExists(atPath: path) { return .exists(trimmed) }
        return nil
    }

    /// Creates the file or folder the inline field named; the new path on success.
    func create(_ name: String, folder: Bool, in parent: String) -> Result<String, Failure> {
        if let failure = clash(name, in: parent) { return .failure(failure) }
        let path = parent + "/" + name.trimmingCharacters(in: .whitespaces)
        do {
            if folder {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
            } else if !FileManager.default.createFile(atPath: path, contents: Data()) {
                return .failure(.system("Kore couldn't create \(name)."))
            }
        } catch {
            return .failure(.system(error.localizedDescription))
        }
        place(path, isFolder: folder)
        rebuild()
        reload([parent])
        return .success(path)
    }

    func rename(_ path: String, to name: String) -> Result<String, Failure> {
        let parent = (path as NSString).deletingLastPathComponent
        let target = parent + "/" + name.trimmingCharacters(in: .whitespaces)
        if target == path { return .success(path) }
        // A case-only rename is the same file on macOS.
        if target.lowercased() != path.lowercased(), let failure = clash(name, in: parent) { return .failure(failure) }
        do { try FileManager.default.moveItem(atPath: path, toPath: target) } catch {
            return .failure(.system(error.localizedDescription))
        }
        // The new name shows at once, not after the folder is listed again.
        follow(path, to: target)
        if selection == path { selection = target }
        rebuild()
        reload([parent])
        return .success(target)
    }

    func trash(_ path: String) -> Failure? {
        trash([path]).failure
    }

    /// Sends `paths` to the Trash; what went, and where it is now, so undo can bring it back.
    func trash(_ paths: [String]) -> (done: [Trashed], failure: Failure?) {
        var done: [Trashed] = []
        var failure: Failure?
        for path in paths {
            var trashed: NSURL?
            do { try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &trashed) } catch {
                failure = .system(error.localizedDescription)
                continue
            }
            if let trashed = trashed as URL? { done.append(Trashed(path: path, trashed: trashed)) }
        }
        if !paths.isEmpty, picked.contains(where: paths.contains) || selection.map(paths.contains) == true { pickOnly(nil) }
        for item in done { unplace(item.path) }
        rebuild()
        reloadFolders(of: paths)
        return (done, failure)
    }

    /// One item in the Trash and where it came from.
    struct Trashed: Sendable {
        let path: String
        let trashed: URL
    }

    /// Brings trashed items back where they were (undo of a trash, last first).
    func restore(_ items: [Trashed]) -> Failure? {
        var failure: Failure?
        for item in items.reversed() {
            do { try FileManager.default.moveItem(at: item.trashed, to: URL(fileURLWithPath: item.path)) } catch {
                failure = .system(error.localizedDescription)
            }
        }
        for item in items { place(item.path, isFolder: isFolder(item.path)) }
        if let last = items.last { selection = last.path }
        rebuild()
        reloadFolders(of: items.map(\.path))
        return failure
    }

    private func reloadFolders(of paths: [String]) {
        reload(Set(paths.map(parent(of:))))
    }

    // MARK: - Choosing several (VS Code's ⌘ and ⇧ clicks)

    /// The chosen paths in the tree's order: the picked rows, or the one selection.
    var chosen: [String] {
        guard !picked.isEmpty else { return selection.map { [$0] } ?? [] }
        let order = rows.map(\.id)
        return order.filter(picked.contains) + picked.subtracting(order).sorted()
    }

    /// The chosen paths without any that sit inside another chosen folder (what a trash, move
    /// or copy acts on).
    var chosenTops: [String] { Self.tops(chosen) }

    nonisolated static func tops(_ paths: [String]) -> [String] {
        paths.filter { path in !paths.contains { $0 != path && path.hasPrefix($0 + "/") } }
    }

    /// Whether `row` is among the chosen.
    func isChosen(_ row: Row) -> Bool {
        if picked.isEmpty { return selection.map(row.shows) ?? false }
        return picked.contains(row.id)
    }

    /// A plain click or arrow: just this row.
    func pickOnly(_ path: String?) {
        // Unchanged is left alone: a write tells every row that reads it to draw again.
        choices += 1
        if !picked.isEmpty { picked = [] }
        anchor = path
        if selection != path { selection = path }
    }

    /// Esc in the tree steps back, as VS Code's: several chosen to the one with the keys, then
    /// that one to nothing (New File then goes in the folder itself). False when nothing was
    /// chosen, so Esc goes on to whatever else it does.
    @discardableResult func stepBack() -> Bool {
        if !picked.isEmpty {
            pickOnly(selection)
        } else if selection != nil {
            pickOnly(nil)
        } else {
            return false
        }
        return true
    }

    /// ⌘-click: this row in or out of the choice; the keys go to it.
    func pickToggle(_ path: String) {
        var next = picked.isEmpty ? Set(selection.map { [$0] } ?? []) : picked
        if next.contains(path) { next.remove(path) } else { next.insert(path) }
        anchor = path
        if next.count <= 1 {
            if !picked.isEmpty { picked = [] }
            if selection != next.first { selection = next.first }
        } else {
            picked = next
            selection = next.contains(path) ? path : chosen.first(where: next.contains)
        }
    }

    /// ⇧-click or ⇧-arrow: every row from the anchor to `path`.
    func pickRange(to path: String) {
        let from = anchor ?? selection ?? path
        let span = Self.span(rows.map(\.id), from: from, to: path)
        anchor = from
        if span.count <= 1 {
            if !picked.isEmpty { picked = [] }
        } else if picked != Set(span) {
            picked = Set(span)
        }
        if selection != path { selection = path }
    }

    /// ⌘A: every row shown.
    func pickAll() {
        let all = rows.filter { $0.kind == .node }.map(\.id)
        guard all.count > 1 else { return }
        anchor = all.first
        picked = Set(all)
        if selection.map(picked.contains) != true { selection = all.first }
    }

    // MARK: - Sticky folders (VS Code's Sticky Scroll)

    /// At most this many folders are pinned over the tree.
    nonisolated static let stickyLimit = 5

    /// The open folders to pin over the tree while `rows[top]` is its top visible row: the
    /// folders it sits in, root-most first, whose own rows have scrolled off (the innermost
    /// `stickyLimit`). Empty at depth 0. Rows are walked back by depth, so the cost is the
    /// distance to the outermost parent, not the tree's size.
    nonisolated static func stickyFolders<R: TreeRowShape>(rows: [R], top: Int) -> [R] {
        guard rows.indices.contains(top) else { return [] }
        var depth = rows[top].depth
        var chain: [R] = []
        var i = top - 1
        while depth > 0, i >= 0 {
            let row = rows[i]
            if row.depth < depth {
                // Only an open folder holds rows; anything else means the walk lost its way.
                guard row.isFolder, row.isOpen else { break }
                chain.append(row)
                depth = row.depth
            }
            i -= 1
        }
        return Array(chain.prefix(stickyLimit).reversed())
    }

    /// The rows between two (both included), in the tree's order; just `to` when `from` isn't shown.
    nonisolated static func span(_ ids: [String], from: String, to: String) -> [String] {
        guard let a = ids.firstIndex(of: from), let b = ids.firstIndex(of: to) else { return [to] }
        return Array(ids[min(a, b)...max(a, b)])
    }

    // MARK: - Compressing (Finder's Compress)

    /// Where Finder's Compress puts the zip of `paths`: "X.zip" beside one item X ("X 2.zip",
    /// "X 3.zip"… when that's taken), "Archive.zip" in the common folder of several.
    nonisolated static func zipPath(for paths: [String]) -> String {
        let folder: String
        let base: String
        if paths.count == 1 {
            folder = (paths[0] as NSString).deletingLastPathComponent
            base = (paths[0] as NSString).lastPathComponent
        } else {
            var common = (paths[0] as NSString).deletingLastPathComponent
            while !paths.allSatisfy({ $0.hasPrefix(common + "/") }), common.count > 1 {
                common = (common as NSString).deletingLastPathComponent
            }
            folder = common
            base = "Archive"
        }
        var n = 1
        while true {
            let path = folder + "/" + base + (n == 1 ? "" : " \(n)") + ".zip"
            if !FileManager.default.fileExists(atPath: path) { return path }
            n += 1
        }
    }

    /// Zips `paths` as Finder's Compress does. ditto runs off the main thread into a scratch
    /// folder on the same disk, and the zip is renamed into place when it's done, then shown and
    /// selected; a failure leaves nothing behind.
    func compress(_ paths: [String]) async -> Failure? {
        guard !paths.isEmpty else { return nil }
        let id = String(UUID().uuidString.prefix(8))
        UILog.event("files-compress", ["id": id, "items": "\(paths.count)", "result": "started"])
        let result = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: Self.zip(paths)) }
        }
        switch result {
        case .success(let zip):
            UILog.event("files-compress", ["id": id, "result": "done"])
            await reload((zip as NSString).deletingLastPathComponent)
            selection = zip
            return nil
        case .failure(let failure):
            UILog.event("files-compress", ["id": id, "result": "failed"])
            return failure
        }
    }

    nonisolated private static func zip(_ paths: [String]) -> Result<String, Failure> {
        let files = FileManager.default
        let name = paths.count == 1 ? (paths[0] as NSString).lastPathComponent : "these items"
        let failed = Failure.system("Kore couldn't compress “\(name)”.")
        let scratch: URL
        do {
            scratch = try files.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: zipPath(for: paths)), create: true)
        } catch {
            return .failure(failed)
        }
        defer { try? files.removeItem(at: scratch) }
        var source = paths[0]
        var keepParent = true
        if paths.count > 1 {
            // Several: copies (clones on APFS) in one folder, zipped without it.
            let staged = scratch.appendingPathComponent("Archive").path
            do {
                try files.createDirectory(atPath: staged, withIntermediateDirectories: false)
                for path in paths { try files.copyItem(atPath: path, toPath: staged + "/" + (path as NSString).lastPathComponent) }
            } catch {
                return .failure(failed)
            }
            source = staged
            keepParent = false
        }
        let temp = scratch.appendingPathComponent("archive.zip").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc"] + (keepParent ? ["--keepParent"] : []) + [source, temp]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return .failure(failed) }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return .failure(failed) }
        // The name again: another zip may have taken it meanwhile.
        let target = zipPath(for: paths)
        do { try files.moveItem(atPath: temp, toPath: target) } catch { return .failure(failed) }
        return .success(target)
    }

    // MARK: - Moving and copying (drag in the tree)

    /// What to do when a dropped item's name is taken in the folder.
    enum Collision { case replace, keepBoth, cancel }

    /// One move or copy that was done, with what undoing it needs.
    struct Transfer: Sendable {
        let from: String
        let to: String
        let copied: Bool
        /// What was at `to` before, now in the Trash (a replace).
        let replaced: URL?
    }

    /// Whether `source` can go into `folder`: never into itself or below it; a move into its
    /// own folder does nothing (a copy there makes a "copy").
    func canDrop(_ source: String, into folder: String, copy: Bool) -> Bool {
        guard folder != source, !folder.hasPrefix(source + "/") else { return false }
        return copy || (source as NSString).deletingLastPathComponent != folder
    }

    /// Moves or copies each of `sources` into `folder`, asking `collision` when a name is
    /// taken (Cancel stops the rest). Moved folders stay open; the selection follows the last
    /// item; `moved` is told each move so open tabs follow. The copying and moving run off the
    /// main thread (a big folder takes a while), one transfer after another.
    func transfer(
        _ sources: [String], into folder: String, copy: Bool, collision: (String) async -> Collision,
        moved: (String, String) -> Void
    ) async -> (done: [Transfer], failure: Failure?) {
        // In turn: this one's end is what the next waits for.
        let (end, ended) = AsyncStream<Void>.makeStream()
        let previous = fileWork
        fileWork = Task { for await _ in end {} }
        fileWorks += 1
        defer {
            fileWorks -= 1
            ended.finish()
        }
        await previous?.value
        var done: [Transfer] = []
        var failure: Failure?
        let manager = FileManager.default
        items: for source in sources where canDrop(source, into: folder, copy: copy) {
            let name = (source as NSString).lastPathComponent
            var target = folder + "/" + name
            var replaced: URL?
            if target == source {
                target = Self.unusedName(for: name, in: folder)
            } else if manager.fileExists(atPath: target) {
                switch await collision(name) {
                case .cancel:
                    break items
                case .keepBoth:
                    target = Self.unusedName(for: name, in: folder)
                case .replace:
                    let taken = target
                    switch await Self.offMain({ () throws -> URL? in
                        var trashed: NSURL?
                        try FileManager.default.trashItem(at: URL(fileURLWithPath: taken), resultingItemURL: &trashed)
                        return trashed as URL?
                    }) {
                    case .success(let trashed): replaced = trashed
                    case .failure(let error):
                        failure = error
                        continue items
                    }
                }
            }
            let to = target
            let result = await Self.offMain {
                if copy { try FileManager.default.copyItem(atPath: source, toPath: to) } else { try FileManager.default.moveItem(atPath: source, toPath: to) }
            }
            if case .failure(let error) = result {
                failure = error
                // What the replace sent to the Trash goes back where it was.
                if let replaced { try? manager.moveItem(at: replaced, to: URL(fileURLWithPath: target)) }
                continue
            }
            if copy {
                place(target, isFolder: isFolder(source))
            } else {
                follow(source, to: target)
                moved(source, target)
            }
            done.append(Transfer(from: source, to: target, copied: copy, replaced: replaced))
        }
        if let last = done.last {
            if folder != root { expanded.insert(folder) }
            selection = last.to
        }
        rebuild()
        reloadAround(done)
        return (done, failure)
    }

    /// File work on a background thread; its error as a failure.
    nonisolated private static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async -> Result<T, Failure> {
        await Task.detached(priority: .userInitiated) {
            do { return .success(try work()) } catch { return .failure(.system(error.localizedDescription)) }
        }.value
    }

    /// Puts transfers back: a copy goes to the Trash, a move goes home, and what a replace sent
    /// to the Trash comes back. Last first. `moved` is told each move back.
    func undo(_ transfers: [Transfer], moved: (String, String) -> Void) -> Failure? {
        var failure: Failure?
        let manager = FileManager.default
        for transfer in transfers.reversed() {
            do {
                if transfer.copied {
                    try manager.trashItem(at: URL(fileURLWithPath: transfer.to), resultingItemURL: nil)
                    unplace(transfer.to)
                } else {
                    try manager.moveItem(atPath: transfer.to, toPath: transfer.from)
                    follow(transfer.to, to: transfer.from)
                    moved(transfer.to, transfer.from)
                }
                if let replaced = transfer.replaced { try manager.moveItem(at: replaced, to: URL(fileURLWithPath: transfer.to)) }
            } catch {
                failure = .system(error.localizedDescription)
            }
        }
        if let first = transfers.first { selection = first.from }
        rebuild()
        reloadAround(transfers)
        return failure
    }

    /// Does transfers again after an undo, the way they were done.
    func redo(_ transfers: [Transfer], moved: (String, String) -> Void) -> (done: [Transfer], failure: Failure?) {
        var done: [Transfer] = []
        var failure: Failure?
        let manager = FileManager.default
        for transfer in transfers {
            do {
                var replaced: URL?
                if manager.fileExists(atPath: transfer.to) {
                    var trashed: NSURL?
                    try manager.trashItem(at: URL(fileURLWithPath: transfer.to), resultingItemURL: &trashed)
                    replaced = trashed as URL?
                }
                if transfer.copied {
                    try manager.copyItem(atPath: transfer.from, toPath: transfer.to)
                    place(transfer.to, isFolder: isFolder(transfer.from))
                } else {
                    try manager.moveItem(atPath: transfer.from, toPath: transfer.to)
                    follow(transfer.from, to: transfer.to)
                    moved(transfer.from, transfer.to)
                }
                done.append(Transfer(from: transfer.from, to: transfer.to, copied: transfer.copied, replaced: replaced))
            } catch {
                failure = .system(error.localizedDescription)
            }
        }
        if let last = done.last { selection = last.to }
        rebuild()
        reloadAround(done)
        return (done, failure)
    }

    /// A renamed or moved item shows at its new place at once, and a moved folder keeps its
    /// open folders and listings, at their new paths.
    private func follow(_ old: String, to new: String) {
        let folder = isFolder(old)
        unplace(old)
        place(new, isFolder: folder)
        let moved = expanded.filter { $0 == old || $0.hasPrefix(old + "/") }
        for path in moved {
            expanded.remove(path)
            expanded.insert(new + path.dropFirst(old.count))
        }
        for (key, nodes) in children where key == old || key.hasPrefix(old + "/") {
            children[key] = nil
            children[new + key.dropFirst(old.count)] = nodes.map {
                Node(path: new + $0.path.dropFirst(old.count), name: $0.name, isFolder: $0.isFolder)
            }
        }
        // Renamed: as many folders, under new names.
        noteScope()
    }

    private func reloadAround(_ transfers: [Transfer]) {
        reload(Set(transfers.flatMap { [parent(of: $0.from), parent(of: $0.to)] }))
    }

    /// "name copy.ext", then "name copy 2.ext"…, as VS Code names a kept or duplicated item.
    nonisolated static func unusedName(for name: String, in folder: String) -> String {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        let suffix = ext.isEmpty || base.isEmpty ? "" : "." + ext
        let stem = base.isEmpty ? name : base
        var n = 1
        while true {
            let candidate = stem + (n == 1 ? " copy" : " copy \(n)") + suffix
            let path = folder + "/" + candidate
            if !FileManager.default.fileExists(atPath: path) { return path }
            n += 1
        }
    }

    private func reload(_ folder: String) async {
        await load(folder, rebuilding: false)
        rebuild()
    }

    /// The folder new items go in: the selection's folder, or the root.
    func targetFolder() -> String {
        guard let selection else { return root }
        if row(showing: selection)?.isFolder == true { return selection }
        return (selection as NSString).deletingLastPathComponent
    }

    func startNew(folder isFolder: Bool) {
        let parent = targetFolder()
        if parent != root { expanded.insert(parent) }
        edit = isFolder ? .newFolder(parent: parent) : .newFile(parent: parent)
    }
}

/// A tree row as sticky folders read it (the Files and box explorers' rows).
protocol TreeRowShape {
    var id: String { get }
    var depth: Int { get }
    var isFolder: Bool { get }
    var isOpen: Bool { get }
}

extension FilesStore.Row: TreeRowShape {}

/// The listed folders and open files, as the watcher's queue reads them (`FilesStore.worth`):
/// set on main, read under a lock.
final class WatchScope: @unchecked Sendable {
    private let lock = NSLock()
    private var _folders: Set<String> = []
    private var _files: Set<String> = []

    var folders: Set<String> {
        get { lock.withLock { _folders } }
        set { lock.withLock { _folders = newValue } }
    }

    var files: Set<String> {
        get { lock.withLock { _files } }
        set { lock.withLock { _files = newValue } }
    }

    var now: (folders: Set<String>, files: Set<String>) { lock.withLock { (_folders, _files) } }
}
