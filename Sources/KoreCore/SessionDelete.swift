import Foundation

/// Deleting an archived chat for good (the owner via Kore-main, 2026-12-03: "I want them gone from
/// my device as well"). Only the owner, on History's Delete, and only one chat's own files: the
/// one place Kore removes anything under `~/.claude` or `~/.codex`. Codex deletes its own thread
/// (`thread/delete`: its rollout and its state together); Claude has no delete of its own, so
/// Kore removes exactly that session's transcript (`<id>.jsonl`) and the folder named for it
/// beside it (`<id>/`: its sub-agents and tool results). Nothing is matched by pattern.
public enum SessionDelete {
    /// A session id as the CLIs make them (uuids): letters, digits and `-`, so a name made from it
    /// is that one file and never a path.
    public static func plainID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && id != "-" && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// Claude's own files for session `id`, those there now: `transcript` (`<id>.jsonl`, in one of
    /// `projects`' folders) and the folder named `<id>` beside it. None when the transcript isn't
    /// that session's, or isn't one folder down in `projects`.
    public static func claudeFiles(_ id: String, transcript: URL, projects: URL = ClaudeHistory.projectsDirectory) -> [URL] {
        guard plainID(id), transcript.lastPathComponent == id + ".jsonl" else { return [] }
        let project = transcript.deletingLastPathComponent()
        guard project.deletingLastPathComponent().standardizedFileURL.path == projects.standardizedFileURL.path else { return [] }
        let folder = project.appendingPathComponent(id, isDirectory: true)
        return [transcript, folder].filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// What they take on disk: a folder's files counted whole; links counted, never followed.
    public static func bytes(_ urls: [URL]) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isSymbolicLinkKey, .isDirectoryKey]
        func size(_ url: URL) -> Int64 {
            guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
            return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        var total: Int64 = 0
        for url in urls {
            let values = try? url.resourceValues(forKeys: keys)
            guard values?.isDirectory == true, values?.isSymbolicLink != true else {
                total += size(url)
                continue
            }
            let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [])
            while let file = walk?.nextObject() as? URL { total += size(file) }
        }
        return total
    }

    /// Removes them for good (not to the Trash): the folder first, the transcript last, so a
    /// failure part way leaves the chat listed. Whether all are gone.
    @discardableResult
    public static func remove(_ urls: [URL]) -> Bool {
        let ordered = urls.filter { $0.pathExtension != "jsonl" } + urls.filter { $0.pathExtension == "jsonl" }
        for url in ordered where FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) } catch { return false }
        }
        return true
    }

    /// "3.1 GB", as Finder says it.
    public static func shown(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

extension CodexHistory {
    /// Deletes a thread for good, Codex's own way (`thread/delete`: its rollout, archived or
    /// not, and its entry in Codex's state).
    public static func delete(_ id: String, in folder: URL, executable: URL? = nil) async throws {
        let server = try await CodexAppServer.start(cwd: folder, executable: executable)
        defer { Task { await server.close() } }
        _ = try await server.request("thread/delete", ["threadId": .string(id)])
    }
}
