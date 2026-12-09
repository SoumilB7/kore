import Foundation

// Claude has no session delete: remove exactly <id>.jsonl and <id>/, never by pattern.
public enum SessionDelete {
    // Only uuid-shaped ids pass, so a file name built from one can never become a path.
    public static func plainID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && id != "-" && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    public static func claudeFiles(_ id: String, transcript: URL, projects: URL = ClaudeHistory.projectsDirectory) -> [URL] {
        guard plainID(id), transcript.lastPathComponent == id + ".jsonl" else { return [] }
        let project = transcript.deletingLastPathComponent()
        guard project.deletingLastPathComponent().standardizedFileURL.path == projects.standardizedFileURL.path else { return [] }
        let folder = project.appendingPathComponent(id, isDirectory: true)
        return [transcript, folder].filter { FileManager.default.fileExists(atPath: $0.path) }
    }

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

    @discardableResult
    public static func remove(_ urls: [URL]) -> Bool {
        let ordered = urls.filter { $0.pathExtension != "jsonl" } + urls.filter { $0.pathExtension == "jsonl" }
        for url in ordered where FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) } catch { return false }
        }
        return true
    }

    public static func shown(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

extension CodexHistory {
    public static func delete(_ id: String, in folder: URL, executable: URL? = nil) async throws {
        let server = try await CodexAppServer.start(cwd: folder, executable: executable)
        defer { Task { await server.close() } }
        _ = try await server.request("thread/delete", ["threadId": .string(id)])
    }
}
