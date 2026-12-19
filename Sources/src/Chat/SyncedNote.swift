import Foundation
import KoreCore

package enum SyncedNote {
    static func text(other: String) -> String {
        "This folder is synced with \(other), and Kore may switch this chat between the two machines often: "
            + "a switch stops the CLI here and resumes the same conversation there, and only the side it is on runs anything. "
            + "Don't count on processes, terminals, servers, ports or temp files outside this folder still being there after a switch; "
            + "work you detached yourself (setsid, nohup, tmux, docker) isn't stopped by a switch and keeps running on the side it started; "
            + "keep work in the folder, and check what's running again when you carry on."
    }

    static let priorMost = 64 << 10
    static let kept = 32

    package static func file(adding base: URL?, other: String, in folder: URL) -> URL? {
        let prior = base.flatMap { FileBytes.head($0, priorMost + 1) }
        guard (prior?.count ?? 0) <= priorMost else { return base }
        let text = [text(other: other), prior.map { String(decoding: $0, as: UTF8.self) }].compactMap(\.self).joined(separator: "\n\n")
        let name = "synced-\(KoreLog.hash(text)).md"
        let url = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        prune(folder)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(text.utf8).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url
        } catch {
            return base
        }
    }

    static func prune(_ folder: URL) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let notes = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("synced-") && $0.pathExtension == "md" }
        guard notes.count >= kept else { return }
        let dated = notes.map { ($0, (try? $0.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast) }.sorted { $0.1 < $1.1 }
        for (url, _) in dated.prefix(notes.count - kept + 1) { try? FileManager.default.removeItem(at: url) }
    }
}
