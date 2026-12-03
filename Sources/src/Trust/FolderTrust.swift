import Foundation
import KoreCore
import Observation

/// Folder trust (the owner, 2026-12-03, from the file audit's M3 and M4): asked once, the first
/// time a folder opens in Kore. A restricted folder's chats still work, but what the folder itself
/// says to run stays off: Claude's project and local settings (their hooks, status line, key
/// helper, and the MCP servers `.mcp.json` names), its Codex `.codex` config (hooks and MCP servers
/// among it) and its Python environments as notebook kernels.
/// Kore keeps the answers in its own record (0600), never in the CLIs' homes. A box's folders are
/// decided on the Mac and kept here by box; the box keeps a copy its own launches read
/// (`folder.trust`).
@MainActor @Observable
package final class FolderTrust {
    package enum State: String, Codable, Sendable { case trusted, restricted }

    private struct Record: Codable {
        var version = 1
        /// This machine's folders, by path.
        var folders: [String: State] = [:]
        /// A box's folders, by box id, then path on the box.
        var boxes: [String: [String: State]] = [:]
        /// Boxes whose folders from before trust were taken as trusted.
        var seededBoxes: [String] = []
    }

    @ObservationIgnored package let file: URL
    /// What an undecided folder counts as: restricted, on the Mac (it asks) and on a box (until a
    /// Mac decides; the folders a box served before trust are seeded trusted).
    @ObservationIgnored private let undecided: State
    private var record: Record
    /// No record yet when this one was read: the folders Kore already had are trusted (`seed`).
    @ObservationIgnored package private(set) var isNew: Bool
    /// A folder's state changed (`set`): its path, and its box for a box's.
    @ObservationIgnored package var changed: ((_ box: String?, _ folder: String, _ state: State) -> Void)?

    package init(file: URL, undecided: State = .restricted) {
        self.file = file
        self.undecided = undecided
        if let data = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(Record.self, from: data) {
            self.record = record
            isNew = false
        } else {
            record = Record()
            isNew = !FileManager.default.fileExists(atPath: file.path)
        }
    }

    /// The Mac's: in Kore's own folder.
    package static var shared = FolderTrust(file: KoreFolders.support.appendingPathComponent("folder-trust.json"))

    /// A folder's path as the record keeps it: symlinks resolved, so another name for it is the
    /// same folder.
    package static func key(_ folder: URL) -> String {
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    // MARK: Reading

    /// What was decided for `folder`; nil when it hasn't been.
    package func state(_ folder: URL) -> State? { record.folders[Self.key(folder)] }

    package func state(box: String, folder: String) -> State? { record.boxes[box]?[Self.boxKey(folder)] }

    /// Whether `folder`'s own settings stay off: restricted, or undecided where that counts so.
    package func isRestricted(_ folder: URL) -> Bool { (state(folder) ?? undecided) == .restricted }

    package func isRestricted(box: String, folder: String) -> Bool { (state(box: box, folder: folder) ?? undecided) == .restricted }

    /// A file's: the nearest folder holding it with a decision; none, what undecided counts as.
    package func isRestricted(containing url: URL) -> Bool {
        var path = Self.key(url)
        while true {
            if let state = record.folders[path] { return state == .restricted }
            guard path != "/", let cut = path.lastIndex(of: "/") else { return undecided == .restricted }
            path = cut == path.startIndex ? "/" : String(path[..<cut])
        }
    }

    // MARK: Deciding

    package func set(_ folder: URL, _ state: State) {
        let key = Self.key(folder)
        guard record.folders[key] != state else { return }
        record.folders[key] = state
        save()
        changed?(nil, key, state)
    }

    package func set(box: String, folder: String, _ state: State) {
        let key = Self.boxKey(folder)
        guard record.boxes[box]?[key] != state else { return }
        record.boxes[box, default: [:]][key] = state
        save()
        changed?(box, key, state)
    }

    /// The first record: every folder Kore already had is trusted, so nothing asks about the
    /// owner's own work. Only when there was no record.
    package func seed(_ folders: [URL]) {
        guard isNew else { return }
        isNew = false
        for folder in folders { record.folders[Self.key(folder)] = record.folders[Self.key(folder)] ?? .trusted }
        save()
    }

    /// The same once per box: its folders from before trust, the first time it lists them.
    package func seed(box: String, folders: [String]) {
        guard !record.seededBoxes.contains(box) else { return }
        record.seededBoxes.append(box)
        for folder in folders { record.boxes[box, default: [:]][Self.boxKey(folder)] = record.boxes[box]?[Self.boxKey(folder)] ?? .trusted }
        save()
    }

    /// A box's folder path: as written, without a trailing slash (the Mac can't resolve its links).
    private static func boxKey(_ folder: String) -> String {
        folder.count > 1 && folder.hasSuffix("/") ? String(folder.dropLast()) : folder
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? SecretFile.write(data, to: file)
    }
}
