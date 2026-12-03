import Foundation

/// A folder's files at one moment, as a git tree, so a turn's changes can be read back as a
/// diff, including edits the CLIs don't report (shell commands like `sed`, formatters).
///
/// The tree is built in a throwaway index copied from the repo's own, so only changed files
/// are hashed, and the repo's index, branches and working files are never touched. The one
/// trace is git objects for the snapshotted files in `.git/objects`, which `git gc` prunes.
///
/// Left out, as if ignored (the file audit's M10 and X1, 2026-12-03): untracked files over
/// `untrackedMax`, hashed again before every send otherwise (600 MB held each send about 8 s),
/// and submodules, which `add` checks by starting git in each under the submodule's own config.
/// A submodule keeps the commit the repo's index records for it.
public struct GitSnapshot: Sendable {
    /// The repository's top level.
    public let root: URL
    /// The snapshotted folder, relative to `root` ("" for the root itself).
    let scope: String
    let tree: String
    /// Untracked files left out for their size, relative to the folder: a turn's diff doesn't
    /// show them, and a restore takes what the CLI's tools said of them (as for ignored files).
    let skipped: Set<String>
    /// The tree's id (a restore reads the files as they were from it).
    public var treeId: String { tree }

    /// An untracked file bigger than this isn't in a snapshot (`FileCap.snapshot`: git would copy
    /// each into the repo's objects at every turn, a model's weights, a dataset).
    public static let untrackedMax = FileCap.snapshot

    /// Snapshot of `folder` (and everything under it that isn't ignored). `after`: the turn's
    /// start snapshot, whose left-out files stay out (else they'd read as made) and whose kept
    /// ones stay in (else they'd read as deleted). Nil outside a git work tree, or if git fails.
    /// Runs git off the calling actor.
    public static func take(_ folder: URL, after start: GitSnapshot? = nil) async -> GitSnapshot? {
        guard let (root, scope, realIndex) = await place(of: folder) else { return nil }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("Kore", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let index = tmp.appendingPathComponent("snapshot-\(UUID().uuidString).index")
        defer { try? FileManager.default.removeItem(at: index) }
        // Starting from the real index keeps git's stat cache, so unchanged files aren't re-read.
        try? FileManager.default.copyItem(at: realIndex, to: index)

        let env = ["GIT_INDEX_FILE": index.path]
        // The folder's own filter drivers, read once for this snapshot's runs (`Git`).
        guard let filters = await Git.filters(in: folder),
            let submodules = await submodules(in: folder, index: realIndex, filters: filters),
            let skipped = await bigUntracked(in: folder, env: env, after: start, filters: filters)
        else {
            places.withLock { $0[folder.path] = nil }
            return nil
        }
        let left = (submodules + skipped.sorted()).map { ":(exclude,literal)" + $0 }
        guard let add = await Git.run(["add", "-A", "--", "."] + left, in: folder, env: env, filters: filters), add.status == 0,
            let write = await Git.run(["write-tree"], in: folder, env: env, filters: filters), write.status == 0
        else {
            // The repo may have moved or gone: ask again next time.
            places.withLock { $0[folder.path] = nil }
            return nil
        }
        let tree = write.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tree.isEmpty else { return nil }
        return GitSnapshot(root: root, scope: scope, tree: tree, skipped: skipped)
    }

    /// Untracked files under `folder` over `untrackedMax` (by `lstat`: a link is its own small
    /// file), relative to it; with `start`, its left-out ones too, less any its tree holds.
    private static func bigUntracked(in folder: URL, env: [String: String], after start: GitSnapshot?, filters: [String]) async
        -> Set<String>?
    {
        guard let listed = await Git.data(["ls-files", "-o", "--exclude-standard", "-z", "--", "."], in: folder, env: env, filters: filters),
            listed.status == 0
        else { return nil }
        var big: Set<String> = []
        for name in listed.output.split(separator: 0) {
            let path = String(decoding: name, as: UTF8.self)
            var info = stat()
            guard lstat(folder.appendingPathComponent(path).path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                Int(info.st_size) > untrackedMax
            else { continue }
            big.insert(path)
        }
        guard let start else { return big }
        let grown = big.subtracting(start.skipped)
        if !grown.isEmpty {
            // Kept at the start (smaller then): kept now, so the diff shows what the turn did.
            guard let held = await Git.data(["ls-tree", "-z", "--name-only", start.tree, "--"] + grown.sorted(), in: folder, filters: filters),
                held.status == 0
            else { return nil }
            big.subtract(held.output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
        }
        return big.union(start.skipped)
    }

    /// Submodules under `folder` as the repo's index records them, relative to it; read again
    /// only when the index changes.
    private static func submodules(in folder: URL, index: URL, filters: [String]) async -> [String]? {
        guard let file = try? FileManager.default.attributesOfItem(atPath: index.path) else { return [] }
        let stamp = Stamp(
            node: (file[.systemFileNumber] as? NSNumber)?.intValue, size: (file[.size] as? NSNumber)?.intValue,
            at: file[.modificationDate] as? Date)
        if let known = gitlinks.withLock({ $0[folder.path] }), known.stamp == stamp { return known.paths }
        guard let listed = await Git.data(["ls-files", "-s", "-z", "--", "."], in: folder, filters: filters), listed.status == 0
        else { return nil }
        // "160000 <sha> <stage>\t<path>" for each.
        let paths = listed.output.split(separator: 0).compactMap { entry -> String? in
            let line = String(decoding: entry, as: UTF8.self)
            guard line.hasPrefix("160000 "), let tab = line.firstIndex(of: "\t") else { return nil }
            return String(line[line.index(after: tab)...])
        }
        gitlinks.withLock { $0[folder.path] = (stamp, paths) }
        return paths
    }

    private struct Stamp: Equatable {
        var node: Int?
        var size: Int?
        var at: Date?
    }

    private static let gitlinks = Locked<[String: (stamp: Stamp, paths: [String])]>([:])

    /// Where a folder's repository is (its top level, the folder's path in it, its index), asked
    /// of git once per folder: it was one of the three git runs before every send.
    private static let places = Locked<[String: (root: URL, scope: String, index: URL)]>([:])

    private static func place(of folder: URL) async -> (root: URL, scope: String, index: URL)? {
        if let known = places.withLock({ $0[folder.path] }) { return known }
        guard
            let info = await Git.run(["rev-parse", "--show-toplevel", "--show-prefix", "--git-path", "index"], in: folder),
            info.status == 0
        else { return nil }
        let lines = info.output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 3 else { return nil }
        let root = URL(fileURLWithPath: lines[0], isDirectory: true)
        let scope = lines[1].hasSuffix("/") ? String(lines[1].dropLast()) : lines[1]
        let index = lines[2].hasPrefix("/") ? URL(fileURLWithPath: lines[2]) : folder.appendingPathComponent(lines[2])
        let place = (root, scope, index)
        places.withLock { $0[folder.path] = place }
        return place
    }

    /// What changed in the snapshotted folder between `self` and `later`, one entry per
    /// file, with absolute paths. Empty when nothing changed or git fails.
    public func changes(to later: GitSnapshot) async -> [FileChange] {
        guard later.tree != tree else { return [] }
        var args = ["diff-tree", "-r", "-p", "-M", "--no-color", "--no-ext-diff", "--no-textconv", tree, later.tree]
        if !scope.isEmpty { args += ["--", scope] }
        guard let diff = await Git.run(args, in: root), diff.status == 0 else { return [] }
        return UnifiedDiff.files(diff.output, root: root)
    }
}
