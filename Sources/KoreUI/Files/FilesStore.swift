import AppKit
import HostClient
import KoreCore
import Observation

@MainActor @Observable
final class FilesStore {
    struct Node: Equatable, Sendable {
        let path: String
        let name: String
        let isFolder: Bool
    }

    struct Row: Identifiable, Equatable {
        enum Kind: Equatable { case node, newFile, newFolder }

        let id: String
        let names: [String]
        let depth: Int
        let isFolder: Bool
        let isOpen: Bool
        var kind = Kind.node

        var paths: [String] {
            var paths = [id]
            for _ in names.dropLast() { paths.insert((paths[0] as NSString).deletingLastPathComponent, at: 0) }
            return paths
        }

        func shows(_ path: String) -> Bool { id == path || (names.count > 1 && paths.contains(path)) }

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
    @ObservationIgnored private var places: [String: Int] = [:]
    private(set) var git = GitStatus.empty
    private(set) var rootLoaded = false
    private(set) var rootError = false
    private(set) var hasRows = false
    var selection: String? {
        didSet {
            if !picked.isEmpty, selection.map(picked.contains) != true { picked = [] }
        }
    }
    private(set) var picked: Set<String> = []
    @ObservationIgnored var storyHasKeys = false
    @ObservationIgnored private(set) var anchor: String?
    @ObservationIgnored var pointed: String?
    @ObservationIgnored private var choices = 0
    @ObservationIgnored var clipboard: (paths: [String], cut: Bool)?
    @ObservationIgnored weak var undo: UndoManager?
    var dropTarget: String? { dropping.target }
    @ObservationIgnored let dropping = TreeDropping()
    var edit: Edit? {
        didSet { if edit != oldValue { rebuild() } }
    }
    @ObservationIgnored var onChange: (([String]) -> Void)?
    @ObservationIgnored var onGitMove: (([String]) -> Void)?
    @ObservationIgnored var onRootMoved: (() -> Void)?

    @ObservationIgnored private var children: [String: [Node]] = [:] {
        didSet { if children.count != scopeCount { noteScope() } }
    }
    @ObservationIgnored private var scopeCount = 0
    @ObservationIgnored private let scope = WatchScope()
    @ObservationIgnored private var expanded: Set<String> = []
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var gitRefresh: Task<Void, Never>?
    @ObservationIgnored private var gitReading = false
    @ObservationIgnored private var gitAgain = false
    @ObservationIgnored private var moved: Set<String> = []
    @ObservationIgnored private var movedReport: Task<Void, Never>?
    @ObservationIgnored private var reloadQueue: Set<String> = []
    @ObservationIgnored private var placed: Set<String> = []
    @ObservationIgnored private var reloading: Task<Void, Never>?
    @ObservationIgnored private var fileWork: Task<Void, Never>?
    @ObservationIgnored private(set) var fileWorks = 0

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

    func watch(open files: Set<String>) {
        scope.files = files
    }

    nonisolated static let churned: Set<String> = ["node_modules", ".build", "target", "dist", "build", ".next", "DerivedData"]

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

    nonisolated static func inChurned(_ path: String, root: String) -> Bool {
        let below = path.hasPrefix(root + "/") ? path.dropFirst(root.count + 1) : Substring(path)
        return below.split(separator: "/").contains { churned.contains(String($0)) }
    }

    func isExpanded(_ path: String) -> Bool { expanded.contains(path) }

    func state(of path: String) -> GitStatus.State? { git.state(of: path) }

    func relative(_ path: String) -> String {
        path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
    }

    func toggle(_ path: String) {
        if expanded.contains(path) { collapse(path) } else { expand(path) }
    }

    func expand(_ path: String) {
        expanded.insert(path)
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

    func shows(_ path: String) -> Bool { selection == path && row(showing: path)?.id == path }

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

    private func load(_ folder: String, rebuilding: Bool = true) async {
        var listed: [Node]?
        repeat {
            placed.remove(folder)
            listed = await Task.detached { Self.list(folder) }.value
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
            return Node(path: folder + "/" + name, name: name, isFolder: values?.isDirectory == true)
        }
        .sorted(by: ordered)
    }

    nonisolated private static func ordered(_ a: Node, _ b: Node) -> Bool {
        a.isFolder != b.isFolder ? a.isFolder : a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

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

    private func isFolder(_ path: String) -> Bool {
        if let node = children[parent(of: path)]?.first(where: { $0.path == path }) { return node.isFolder }
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &folder) && folder.boolValue
    }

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

    private func withPending(_ listed: [Node]?, in folder: String) -> [Node] {
        guard let listed else { return [] }
        let coming = FileCarries.shared.pending(in: .mac(folder))
        guard !coming.isEmpty else { return listed }
        let names = Set(listed.map(\.name))
        let extra = coming.filter { !names.contains($0.name) }.map { Node(path: folder + "/" + $0.name, name: $0.name, isFolder: $0.isFolder) }
        return (listed + extra).sorted(by: Self.ordered)
    }

    func carriesChanged() { rebuild() }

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

    func parent(of path: String) -> String { (path as NSString).deletingLastPathComponent }

    func row(showing path: String) -> Row? { index(showing: path).map { rows[$0] } }

    func index(showing path: String) -> Int? { places[path] }

    static func places(_ rows: [Row]) -> [String: Int] {
        var places: [String: Int] = [:]
        places.reserveCapacity(rows.count)
        for (i, row) in rows.enumerated() {
            for path in row.names.count > 1 ? row.paths : [row.id] where places[path] == nil { places[path] = i }
        }
        return places
    }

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

    private func changed(_ paths: [String]) {
        var folders: Set<String> = []
        var gitChanged = false
        var files: [String] = []
        var trees: Set<String> = []
        for path in paths {
            if let git = path.range(of: "/.git/") ?? path.range(of: "/.git", options: [.anchored, .backwards]) {
                if path.hasSuffix("/index") || path.hasSuffix("/HEAD") || path.contains("/refs/") {
                    gitChanged = true
                    trees.insert(String(path[..<git.lowerBound]))
                }
                continue
            }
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

    private func refreshGit() {
        guard gitRefresh == nil else {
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

    func clash(_ name: String, in folder: String, except: String? = nil) -> Failure? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.contains("/") { return .invalid }
        let path = folder + "/" + trimmed
        if path != except, FileManager.default.fileExists(atPath: path) { return .exists(trimmed) }
        return nil
    }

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
        // macOS file systems are case-insensitive: a case-only rename is the same file.
        if target.lowercased() != path.lowercased(), let failure = clash(name, in: parent) { return .failure(failure) }
        do { try FileManager.default.moveItem(atPath: path, toPath: target) } catch {
            return .failure(.system(error.localizedDescription))
        }
        follow(path, to: target)
        if selection == path { selection = target }
        rebuild()
        reload([parent])
        return .success(target)
    }

    func trash(_ path: String) -> Failure? {
        trash([path]).failure
    }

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

    struct Trashed: Sendable {
        let path: String
        let trashed: URL
    }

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

    var chosen: [String] {
        guard !picked.isEmpty else { return selection.map { [$0] } ?? [] }
        let order = rows.map(\.id)
        return order.filter(picked.contains) + picked.subtracting(order).sorted()
    }

    var chosenTops: [String] { Self.tops(chosen) }

    nonisolated static func tops(_ paths: [String]) -> [String] {
        paths.filter { path in !paths.contains { $0 != path && path.hasPrefix($0 + "/") } }
    }

    func isChosen(_ row: Row) -> Bool {
        if picked.isEmpty { return selection.map(row.shows) ?? false }
        return picked.contains(row.id)
    }

    func pickOnly(_ path: String?) {
        choices += 1
        if !picked.isEmpty { picked = [] }
        anchor = path
        if selection != path { selection = path }
    }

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

    func pickAll() {
        let all = rows.filter { $0.kind == .node }.map(\.id)
        guard all.count > 1 else { return }
        anchor = all.first
        picked = Set(all)
        if selection.map(picked.contains) != true { selection = all.first }
    }

    nonisolated static let stickyLimit = 5

    nonisolated static func stickyFolders<R: TreeRowShape>(rows: [R], top: Int) -> [R] {
        guard rows.indices.contains(top) else { return [] }
        var depth = rows[top].depth
        var chain: [R] = []
        var i = top - 1
        while depth > 0, i >= 0 {
            let row = rows[i]
            if row.depth < depth {
                guard row.isFolder, row.isOpen else { break }
                chain.append(row)
                depth = row.depth
            }
            i -= 1
        }
        return Array(chain.prefix(stickyLimit).reversed())
    }

    nonisolated static func span(_ ids: [String], from: String, to: String) -> [String] {
        guard let a = ids.firstIndex(of: from), let b = ids.firstIndex(of: to) else { return [to] }
        return Array(ids[min(a, b)...max(a, b)])
    }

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
        let target = zipPath(for: paths)
        do { try files.moveItem(atPath: temp, toPath: target) } catch { return .failure(failed) }
        return .success(target)
    }

    enum Collision { case replace, keepBoth, cancel }

    struct Transfer: Sendable {
        let from: String
        let to: String
        let copied: Bool
        let replaced: URL?
    }

    func canDrop(_ source: String, into folder: String, copy: Bool) -> Bool {
        guard folder != source, !folder.hasPrefix(source + "/") else { return false }
        return copy || (source as NSString).deletingLastPathComponent != folder
    }

    func transfer(
        _ sources: [String], into folder: String, copy: Bool, collision: (String) async -> Collision,
        moved: (String, String) -> Void
    ) async -> (done: [Transfer], failure: Failure?) {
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

    nonisolated private static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async -> Result<T, Failure> {
        await Task.detached(priority: .userInitiated) {
            do { return .success(try work()) } catch { return .failure(.system(error.localizedDescription)) }
        }.value
    }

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
        noteScope()
    }

    private func reloadAround(_ transfers: [Transfer]) {
        reload(Set(transfers.flatMap { [parent(of: $0.from), parent(of: $0.to)] }))
    }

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

protocol TreeRowShape {
    var id: String { get }
    var depth: Int { get }
    var isFolder: Bool { get }
    var isOpen: Bool { get }
}

extension FilesStore.Row: TreeRowShape {}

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
